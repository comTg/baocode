import 'dart:async';

import 'package:baocode/ide/ide_button.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/models/plugins/model_plugin_transport.dart'
    show ModelPluginSite;
import 'package:baocode/models/plugins/plugin_accounts.dart';
import 'package:baocode/models/plugins/plugin_catalog.dart';
import 'package:baocode/models/plugins/plugin_desktop_login.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/settings/pages/qoder_pat_prompt.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

const _version = '0.2.109';
const _confirmTitle =
    'Sign in to Qoder International with a personal access token?';
const _promptTitle = 'Enter Qoder International personal access token';
const _invalidText =
    "That doesn't look like a valid token. It should start with pt-, use "
    'printable ASCII characters without spaces, and be 4096 characters or fewer.';

class _RouteObserver extends NavigatorObserver {
  final List<Route<dynamic>> pushed = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushed.add(route);
    super.didPush(route, previousRoute);
  }
}

Future<BuildContext> pumpApp(
  WidgetTester tester, {
  Size size = const Size(900, 700),
  Locale? locale,
  NavigatorObserver? observer,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      locale: locale,
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      navigatorObservers: [?observer],
      home: const Scaffold(body: SizedBox.expand()),
    ),
  );
  await tester.pumpAndSettle();
  return tester.element(find.byType(Scaffold));
}

void main() {
  testWidgets(
    'international PAT dialogs hand off once, after the vault check',
    (tester) async {
      const site = ModelPluginSite.qoder;
      const token = 'pt-synthetic-ui-check';
      final context = await pumpApp(tester);
      final dialogs = QoderPatDialogs(
        context,
        PluginPackageCatalog.builtIn.release(_version)!,
      );
      final storage = Completer<bool>();
      final store = MemorySecretStore();
      var exchanges = 0;
      final manager = PluginAccountManager.uncoordinated(
        secretStore: store,
        loginAdapter: PluginDesktopLoginAdapter.qoderPatForTesting(
          confirmPatUser: dialogs.confirm,
          prompt: dialogs.prompt,
          isSecureStorageAvailable: () => storage.future,
          exchange:
              ({
                required pat,
                required transactionId,
                required cancelled,
              }) async {
                exchanges++;
                if (pat != token) throw StateError('Unexpected input');
                const machine = 'test-desktop';
                return PluginDesktopLoginResult(
                  site: site,
                  transactionId: transactionId,
                  machineId: machine,
                  credential: PluginLoginCredential(
                    site: site,
                    uid: 'fixture-user',
                    machineId: machine,
                    expiresAtMillis: DateTime.now()
                        .add(const Duration(hours: 1))
                        .millisecondsSinceEpoch,
                    deviceToken: '',
                    deviceRefresh: null,
                    chatToken: 'synthetic-session',
                    chatRefresh: null,
                    deviceChat: false,
                    patAuth: true,
                  ),
                );
              },
        ),
      );
      try {
        final login = manager.login(site);
        await tester.pumpAndSettle();
        expect(find.text(_confirmTitle), findsOneWidget);
        await tester.tap(find.text('Sign in'));
        await tester.pumpAndSettle();
        expect(find.byType(TextField), findsNothing);
        storage.complete(true);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), token);
        await tester.tap(find.text('Sign in'));
        await tester.pumpAndSettle();
        expect(exchanges, 1);
        expect(manager.snapshot(site).status, PluginAccountStatus.connected);
        final connected = await login;
        expect(connected.status, PluginAccountStatus.connected);
        expect(connected.modelsSynced, isFalse);
        expect((await store.read(site.wireName))!.contains(token), isFalse);
        expect(await store.read(ModelPluginSite.qoderCn.wireName), isNull);
      } finally {
        await manager.close();
      }
    },
  );

  testWidgets(
    'confirm dialog explains Qoder International, version, token use, '
    'secure storage and no automatic inference',
    (tester) async {
      final context = await pumpApp(tester);
      final future = confirmQoderPatLogin(context, version: _version);
      await tester.pumpAndSettle();

      expect(find.text(_confirmTitle), findsOneWidget);
      expect(find.textContaining('Qoder International'), findsWidgets);
      expect(
        find.textContaining('unofficial community plugin'),
        findsOneWidget,
      );
      expect(find.textContaining(_version), findsOneWidget);
      expect(find.textContaining('single personal access token'), findsNothing);
      expect(
        find.textContaining('BaoCode sends the token directly to Qoder'),
        findsOneWidget,
      );
      expect(
        find.textContaining('raw personal access token is not saved'),
        findsOneWidget,
      );
      expect(find.textContaining('system secure storage'), findsOneWidget);
      expect(
        find.textContaining('credentials obtained by verifying it'),
        findsOneWidget,
      );
      expect(
        find.textContaining('no conversation or inference is started'),
        findsOneWidget,
      );
      expect(find.byType(TextField), findsNothing);
      expect(find.textContaining('Qoder CN'), findsNothing);
      expect(find.textContaining('国内版'), findsNothing);

      await tester.tap(find.widgetWithText(IdeButton, 'Sign in'));
      await tester.pumpAndSettle();
      expect(await future, isTrue);
      expect(find.text(_confirmTitle), findsNothing);
    },
  );

  testWidgets('confirm dialog cancels via button, Esc and external cancel', (
    tester,
  ) async {
    final context = await pumpApp(tester);

    var future = confirmQoderPatLogin(context, version: _version);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(IdeButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(await future, isFalse);

    future = confirmQoderPatLogin(context, version: _version);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(await future, isFalse);

    final cancel = Completer<void>();
    var completions = 0;
    future =
        confirmQoderPatLogin(
          context,
          version: _version,
          cancelled: cancel.future,
        ).then((value) {
          completions++;
          return value;
        });
    await tester.pumpAndSettle();
    cancel.complete();
    await tester.pumpAndSettle();
    expect(await future, isFalse);
    expect(completions, 1);
    expect(find.text(_confirmTitle, skipOffstage: false), findsNothing);
  });

  testWidgets('prompt masks input, disables learning/autofill/restoration and only '
      'accepts a literal pt- token without trim or truncation', (tester) async {
    final context = await pumpApp(tester);
    final never = Completer<void>();
    var completions = 0;
    String? received;
    final future = promptQoderPat(context, never.future).then((value) {
      completions++;
      received = value;
      return value;
    });
    await tester.pumpAndSettle();

    expect(find.text(_promptTitle), findsOneWidget);
    expect(find.textContaining('Qoder International'), findsWidgets);
    expect(
      find.textContaining('BaoCode sends the token directly to Qoder'),
      findsOneWidget,
    );
    expect(
      find.textContaining('raw personal access token is not saved'),
      findsOneWidget,
    );
    expect(
      find.textContaining('no conversation or inference is started'),
      findsOneWidget,
    );
    expect(find.textContaining('used once'), findsNothing);
    expect(find.textContaining('Qoder CN'), findsNothing);
    expect(find.textContaining('国内版'), findsNothing);

    var field = tester.widget<TextField>(find.byType(TextField));
    expect(field.obscureText, isTrue);
    expect(field.autocorrect, isFalse);
    expect(field.enableSuggestions, isFalse);
    expect(field.enableIMEPersonalizedLearning, isFalse);
    expect(field.autofillHints, isNull);
    expect(field.spellCheckConfiguration, isNotNull);
    expect(field.spellCheckConfiguration!.spellCheckEnabled, isFalse);
    expect(field.restorationId, isNull);
    expect(field.keyboardType, TextInputType.visiblePassword);

    final maxValid = 'pt-${'a' * 4093}';
    final tooLong = 'pt-${'a' * 4094}';
    final invalidTokens = <String>[
      '',
      'pt-',
      'pat-token',
      'PT-token',
      'pt-token ',
      ' pt-token',
      'pt-token\r',
      'pt-token\t',
      'pt-to ken',
      'pt-tokén',
      'pt-tok\x7F',
      tooLong,
    ];
    for (final invalid in invalidTokens) {
      await tester.enterText(find.byType(TextField), invalid);
      await tester.pump();
      expect(find.text(_invalidText), findsNothing);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      expect(
        find.text(_invalidText),
        findsOneWidget,
        reason:
            'rejects ${invalid.length > 20 ? 'length ${invalid.length}' : invalid} (${invalid.codeUnits})',
      );
      expect(find.text(_promptTitle), findsOneWidget);
      expect(completions, 0);
      field = tester.widget<TextField>(find.byType(TextField));
      expect(field.controller!.text, invalid);
    }

    field = tester.widget<TextField>(find.byType(TextField));
    field.controller!.text = 'pt-token\n';
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(find.text(_invalidText), findsOneWidget);
    expect(completions, 0);

    await tester.enterText(find.byType(TextField), maxValid);
    await tester.pump();
    expect(find.text(_invalidText), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(completions, 1);
    expect(received, maxValid);
    expect(await future, maxValid);
    expect(find.text(_promptTitle), findsNothing);
    never.complete();
  });

  testWidgets('repeated Enter submits once and returns the raw token once', (
    tester,
  ) async {
    final context = await pumpApp(tester);
    final cancelled = Completer<void>();
    const token = 'pt-repeat_token-123';
    var completions = 0;
    String? received;
    final future = promptQoderPat(context, cancelled.future).then((value) {
      completions++;
      received = value;
      return value;
    });
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), token);
    await tester.pump();

    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    expect(completions, 1);
    expect(received, token);
    expect(await future, token);
    expect(find.text(_promptTitle), findsNothing);
    cancelled.complete();
    await tester.pumpAndSettle();
    expect(completions, 1);
  });

  testWidgets('cancel, Esc and close clear the input and return null', (
    tester,
  ) async {
    final context = await pumpApp(tester);
    final never = Completer<void>();

    Future<(Future<String?>, TextEditingController)> openAndType() async {
      final future = promptQoderPat(context, never.future);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'pt-secret_abc');
      await tester.pump();
      final controller = tester
          .widget<TextField>(find.byType(TextField))
          .controller!;
      return (future, controller);
    }

    var (future, controller) = await openAndType();
    await tester.tap(find.widgetWithText(IdeButton, 'Cancel'));
    expect(controller.text, isEmpty);
    await tester.pumpAndSettle();
    expect(await future, isNull);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);

    (future, controller) = await openAndType();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(controller.text, isEmpty);
    await tester.pumpAndSettle();
    expect(await future, isNull);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);

    (future, controller) = await openAndType();
    await tester.tap(find.byTooltip('Close Dialog'));
    expect(controller.text, isEmpty);
    await tester.pumpAndSettle();
    expect(await future, isNull);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);

    never.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('external cancellation clears input and closes only its route', (
    tester,
  ) async {
    final context = await pumpApp(tester);

    var cancel = Completer<void>();
    var future = promptQoderPat(context, cancel.future);
    await tester.pumpAndSettle();
    final field = tester.widget<TextField>(find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'pt-external');
    await tester.pump();
    cancel.complete();
    await tester.pumpAndSettle();
    expect(await future, isNull);
    expect(field.controller!.text, isEmpty);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);

    cancel = Completer<void>();
    future = promptQoderPat(context, cancel.future);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'pt-covered');
    await tester.pump();
    final cover = showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(content: Text('cover dialog')),
    );
    await tester.pumpAndSettle();
    expect(find.text('cover dialog'), findsOneWidget);
    cancel.complete();
    await tester.pumpAndSettle();
    expect(await future, isNull);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);
    expect(find.text('cover dialog'), findsOneWidget);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    await cover;

    cancel = Completer<void>();
    future = promptQoderPat(context, cancel.future);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(IdeButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(await future, isNull);
    final later = showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(content: Text('later dialog')),
    );
    await tester.pumpAndSettle();
    cancel.complete();
    await tester.pumpAndSettle();
    expect(find.text('later dialog'), findsOneWidget);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    await later;
  });

  testWidgets('removing the prompt route clears input and returns null', (
    tester,
  ) async {
    final context = await pumpApp(tester);
    final never = Completer<void>();
    final future = promptQoderPat(context, never.future);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'pt-removed');
    await tester.pump();
    final controller = tester
        .widget<TextField>(find.byType(TextField))
        .controller!;
    final route = ModalRoute.of(tester.element(find.text(_promptTitle)))!;
    Navigator.of(context).removeRoute(route);
    await tester.pumpAndSettle();
    expect(await future, isNull);
    expect(controller.text, isEmpty);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);
    never.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('route closed before the prompt builds still returns null', (
    tester,
  ) async {
    final observer = _RouteObserver();
    final context = await pumpApp(tester, observer: observer);
    final navigator = Navigator.of(context);
    final never = Completer<void>();

    var future = promptQoderPat(context, never.future);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);
    navigator.removeRoute(observer.pushed.last);
    await tester.pumpAndSettle();
    expect(await future, isNull);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);

    future = promptQoderPat(context, never.future);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(await future, isNull);
    expect(find.text(_promptTitle, skipOffstage: false), findsNothing);

    never.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('submitted token is not passed as the route result', (
    tester,
  ) async {
    final observer = _RouteObserver();
    final context = await pumpApp(tester, observer: observer);
    final cancelled = Completer<void>();
    final future = promptQoderPat(context, cancelled.future);
    await tester.pumpAndSettle();
    final promptRoute = observer.pushed.last;
    await tester.enterText(find.byType(TextField), 'pt-route_secret');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(await future, 'pt-route_secret');
    expect(await promptRoute.popped, isNull);
    cancelled.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('prompt offers no copy action and does not touch the clipboard', (
    tester,
  ) async {
    final clipboardCalls = <String>[];
    final systemMenuCalls = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData' ||
          call.method == 'Clipboard.getData') {
        clipboardCalls.add(call.method);
      }
      if (call.method.startsWith('ContextMenu.')) {
        systemMenuCalls.add(call.method);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final context = await pumpApp(tester);
    final never = Completer<void>();
    final future = promptQoderPat(context, never.future);
    await tester.pumpAndSettle();
    const token = 'pt-clipboard_secret';
    await tester.enterText(find.byType(TextField), token);
    await tester.pump();
    final controller = tester
        .widget<TextField>(find.byType(TextField))
        .controller!;
    controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: token.length,
    );
    await tester.pump();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(clipboardCalls, isEmpty);

    await tester.tap(find.byType(TextField), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsNothing);
    expect(find.text('Paste'), findsNothing);
    expect(clipboardCalls, isEmpty);
    expect(systemMenuCalls, isEmpty);

    await tester.tap(find.widgetWithText(IdeButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(await future, isNull);
    never.complete();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('dialogs render in Chinese without overflow on a narrow window', (
    tester,
  ) async {
    final context = await pumpApp(
      tester,
      size: const Size(320, 480),
      locale: const Locale('zh'),
    );
    final confirm = confirmQoderPatLogin(context, version: _version);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('使用个人访问令牌登录 Qoder 国际版？'), findsOneWidget);
    expect(find.textContaining('非官方社区插件'), findsOneWidget);
    expect(find.textContaining(_version), findsOneWidget);
    expect(find.textContaining('BaoCode 将令牌直接发送给 Qoder'), findsOneWidget);
    expect(find.textContaining('原始个人访问令牌不会被保存'), findsOneWidget);
    expect(find.textContaining('系统安全存储仅保存核验后换得的凭据'), findsOneWidget);
    expect(find.textContaining('不会自动发起对话或推理'), findsOneWidget);
    expect(find.textContaining('只使用一次'), findsNothing);
    expect(find.textContaining('国内版'), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await confirm, isFalse);

    final never = Completer<void>();
    final prompt = promptQoderPat(context, never.future);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('输入 Qoder 国际版个人访问令牌'), findsOneWidget);
    expect(find.textContaining('Qoder 国际版'), findsWidgets);
    expect(find.textContaining('BaoCode 将令牌直接发送给 Qoder'), findsOneWidget);
    expect(find.textContaining('原始个人访问令牌不会被保存'), findsOneWidget);
    expect(find.textContaining('不会自动发起对话或推理'), findsOneWidget);
    expect(find.textContaining('只使用一次'), findsNothing);
    expect(find.textContaining('国内版'), findsNothing);
    expect(find.text('个人访问令牌'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isTrue,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(await prompt, isNull);
    expect(tester.takeException(), isNull);
    never.complete();
    await tester.pumpAndSettle();
  });
}
