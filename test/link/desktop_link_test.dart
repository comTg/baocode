import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:bao_link/bao_link.dart';
import 'package:bao_markdown/bao_markdown.dart';
import 'package:bao_remote/local.dart' show runGit;
import 'package:baocode/chat/agent_view.dart' show SubagentHeader;
import 'package:baocode/chat/chat_find.dart' show ChatFindBar;
import 'package:baocode/chat/chat_history_view.dart';
import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/chat_session.dart'
    show ChatSession, ComposerMessage;
import 'package:baocode/chat/chat_width.dart';
import 'package:baocode/chat/composer/composer.dart' show ComposerSendButton;
import 'package:baocode/chat/composer/composer_controller.dart';
import 'package:baocode/chat/composer/composer_embeds.dart'
    show ComposerImageChip, ComposerPastedTextChip, ComposerTokenChip;
import 'package:baocode/chat/composer/composer_surface.dart';
import 'package:baocode/chat/composer/suggestion_menu.dart';
import 'package:baocode/chat/panels/context_usage_panel.dart';
import 'package:baocode/chat/panels/goal_panel.dart';
import 'package:baocode/chat/panels/interaction_panel.dart';
import 'package:baocode/chat/panels/queue_panel.dart';
import 'package:baocode/chat/panels/reply_suggestion_bar.dart';
import 'package:baocode/chat/reply_suggestions.dart';
import 'package:baocode/chat/side_panel/file_link.dart';
import 'package:baocode/chat/side_panel/file_open.dart';
import 'package:baocode/chat/side_panel/file_preview.dart';
import 'package:baocode/chat/side_panel/side_panel_controller.dart';
import 'package:baocode/chat/side_panel/side_panel_view.dart';
import 'package:baocode/chat/widgets/chat_minimap.dart';
import 'package:baocode/chat/widgets/context_meter.dart';
import 'package:baocode/chat/widgets/markdown_view.dart';
import 'package:baocode/chat/widgets/text_preview.dart';
import 'package:baocode/chat/widgets/user_message_bubble.dart';
import 'package:baocode/ide/file_service.dart';
import 'package:baocode/ide/ide_code_diff.dart';
import 'package:baocode/ide/ide_explorer.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/claude_code/claude_code_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart' hide TextPreview;
import 'package:baocode/kernel/prompt_suggestions.dart';
import 'package:baocode/kernel/qoder/qoder_balance.dart';
import 'package:baocode/kernel/qoder/qoder_edition.dart';
import 'package:baocode/kernel/qoder/qoder_rounds.dart';
import 'package:baocode/kernel/queued_messages.dart';
import 'package:baocode/link/desktop_file_links.dart';
import 'package:baocode/link/desktop_link.dart' show DesktopSession;
import 'package:baocode/link/link_host.dart';
import 'package:baocode/link/link_platform_io.dart';
import 'package:baocode/link/link_quota.dart';
import 'package:baocode/link/workspace_bridge.dart';
import 'package:baocode/main.dart';
import 'package:baocode/models/codex/codex_service.dart';
import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/settings/app_locale.dart';
import 'package:baocode/settings/app_settings.dart';
import 'package:baocode/sidebar/sidebar.dart';
import 'package:baocode/stash/stash_disk.dart';
import 'package:baocode/stash/stash_store.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:baocode/theme/codicons.dart';
import 'package:baocode/usage/ui/conversation_usage_view.dart';
import 'package:baocode/usage/ui/usage_sections.dart';
import 'package:baocode/usage/usage_ledger.dart';
import 'package:baocode/usage/usage_record.dart';
import 'package:baocode/workspace/window_header/window_header.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart'
    show TapGestureRecognizer, kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../kernel_test.dart' show FakeCli;
import 'fake_link_platform.dart';

Finder _linkedComposer([String placeholder = 'Continue this conversation…']) =>
    find.byWidgetPredicate(
      (widget) => widget is MarkdownEditor && widget.placeholder == placeholder,
    );

Future<void> _enterDraft(
  WidgetTester tester,
  Finder composer,
  String text,
) async {
  tester.widget<MarkdownEditor>(composer).focusNode!.requestFocus();
  await tester.pump();
  tester.testTextInput.enterText(text);
  await tester.pump();
}

void main() {
  // The linked rail can start a Git status request in any widget test.
  // Complete shared process-isolate startup outside the first test's fake
  // clock so later tests never wait on a discarded microtask queue.
  setUpAll(() async {
    await runGit(const ['--version'], workingDirectory: Directory.current.path);
  });

  late MemoryLinkNetwork network;
  late _SharedPlatform clientPlatform;
  late _SharedPlatform hostPlatform;
  late LinkHost client;
  late LinkHost host;
  late Workspace clientWorkspace;
  late Workspace workspace;
  late AgentThread thread;
  late _ApprovalKernel kernel;

  Future<void> setUpLinks({
    bool disposeClientWorkspace = true,
    bool acceptsImages = false,
    LinkQuota? quota,
    KernelDescriptor? hostKernel,
    List<Project> projects = const [Project('BaoCode', '/project')],
    List<Project> clientProjects = const [],
  }) async {
    network = MemoryLinkNetwork();
    hostPlatform = _SharedPlatform(network, 'Studio');
    clientPlatform = _SharedPlatform(network, 'Laptop');
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'fixture',
      label: 'Fixture',
      description: '',
      icon: Icons.bolt,
      create: (_) => kernel = acceptsImages
          ? _ImageApprovalKernel(descriptor)
          : _ApprovalKernel(descriptor),
    );
    workspace = Workspace(
      projects: projects,
      kernels: [hostKernel ?? descriptor],
    );
    clientWorkspace = Workspace(
      projects: clientProjects,
      kernels: [descriptor],
    );
    thread = workspace.startAgent(workspace.projects.first);
    thread.session.attach();
    thread.session.send(const ComposerMessage(text: 'Work before pairing'));
    host = LinkHost(workspace: workspace, platform: hostPlatform, quota: quota);
    client = LinkHost(workspace: clientWorkspace, platform: clientPlatform);
    await host.load();
    await client.load();
    addTearDown(() {
      client.dispose();
      host.dispose();
      if (disposeClientWorkspace) clientWorkspace.dispose();
      workspace.dispose();
    });
  }

  Future<Finder> openLinkedDesktop(
    WidgetTester tester, {
    VoidCallback? beforePairing,
  }) async {
    await setUpLinks(disposeClientWorkspace: false);
    await tester.pump();
    beforePairing?.call();
    await tester.pump();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await tester.pumpAndSettle();
    return _linkedComposer();
  }

  Future<void> closeLinkedDesktop(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  }

  Future<void> pick(WidgetTester tester, String from, String to) async {
    await tester.tap(find.text(from));
    await tester.pumpAndSettle();
    await tester.tap(find.text(to));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
  }

  // Flush image decoding and filesystem work, which run off the test clock.
  Future<void> waitForAsync(WidgetTester tester, bool Function() ready) async {
    for (var attempt = 0; attempt < 100 && !ready(); attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(ready(), isTrue);
  }

  testWidgets(
    'paste a link, continue the hosted chat with Enter, then approve',
    (tester) async {
      await setUpLinks(disposeClientWorkspace: false);
      await tester.pump();
      final offer = (await host.beginDesktopPairing())!;
      final locale = AppLocale();
      addTearDown(locale.dispose);
      await tester.pumpWidget(
        BaoCodeApp(
          workspace: clientWorkspace,
          settings: AppSettings(locale: locale, link: client),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('This Computer'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Connect to a computer'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).last, offer.uri);
      await tester.pump();
      await tester.tap(find.text('Connect'));
      await tester.pumpAndSettle();

      final pending = host.desktopPending!;
      expect(find.text('Compare security codes'), findsOneWidget);
      for (final code in pending.code.toSet()) {
        expect(find.text(code), findsWidgets);
      }
      await tester.tap(find.text('Codes match'));
      await tester.pump();
      expect(
        find.text('Waiting for Studio to allow the connection…'),
        findsOneWidget,
      );
      expect(host.desktopClients, isEmpty);
      expect(host.phones, isEmpty);

      host.approveDesktopPairing();
      await tester.pumpAndSettle();
      final title = thread.title;
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
      expect(find.text('Running on Studio'), findsOneWidget);
      final historyView = tester.widget<ChatHistoryView>(
        find.byType(ChatHistoryView),
      );
      expect(historyView.maxContentWidth, ChatWidth.current.value);
      expect(historyView.minimap, ChatMinimap.enabled.value);
      final composer = _linkedComposer();
      expect(
        find.ancestor(of: composer, matching: find.byType(ComposerSurface)),
        findsOneWidget,
      );
      final remote = client.desktops.session!;
      expect(remote.ready, isTrue);
      expect(remote.acceptsImages, isFalse);
      expect(remote.itemCount, greaterThan(0));
      final history = [
        for (var i = 0; i < remote.itemCount; i++) remote.itemAt(i),
      ];
      expect(
        history.whereType<UserMessageItem>().map((item) => item.text),
        contains('Work before pairing'),
      );
      expect(
        history.whereType<AssistantTextItem>().map((item) => item.text),
        contains('Already worked here.'),
      );
      expect(find.byType(ReplySuggestionBar), findsOneWidget);
      await tester.tap(find.text('Review the changes'));
      await tester.pumpAndSettle();
      final controller =
          (tester.widget<MarkdownEditor>(composer).controller
              as ComposerController);
      expect(controller.text, 'Review the changes');
      const window = MethodChannel('baocode/window');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        window,
        (call) async =>
            call.method == 'heldModifiers' ? {'control': true} : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(window, null));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tap(find.text('Run the checks'));
      await tester.pumpAndSettle();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(controller.text, 'Review the changes\nRun the checks');
      expect(kernel.sent, hasLength(1));

      expect(find.text('Effort · Low'), findsOneWidget);
      await tester.tap(find.text('Fixture Lite'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(kernel.model.selected, 'pro');
      expect(find.text('Effort · High'), findsOneWidget);
      await tester.tap(find.text('Effort · High'));
      await tester.pumpAndSettle();
      expect(find.text('Low'), findsNothing);
      await tester.tap(find.text('Max'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('Effort · Max'), findsOneWidget);
      expect(kernel.sent, hasLength(1));

      expect(remote.choice('permission')?.kernel, 'fixture');
      await pick(tester, 'Agent', 'Ask');
      expect(kernel.mode.selected, 'ask');
      expect(find.text('Ask for approval'), findsNothing);
      await pick(tester, 'Ask', 'Agent');
      expect(find.text('Ask for approval'), findsOneWidget);
      await pick(tester, 'Ask for approval', 'Accept edits');
      expect(kernel.permission.selected, 'acceptEdits');
      expect(find.text('Accept edits'), findsOneWidget);

      tester.widget<MarkdownEditor>(composer).focusNode!.requestFocus();
      await tester.pump();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'nihao',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(kernel.sent, hasLength(1));

      await _enterDraft(tester, composer, 'Continue on Studio');
      await tester.pumpAndSettle();
      expect(find.byType(ReplySuggestionBar), findsNothing);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(kernel.sent, hasLength(1));

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();

      expect(kernel.sent.last.text, 'Continue on Studio');
      expect(kernel.sent.last.notes, contains(ReplySuggestions.on));
      expect(kernel.sentChoices.last, (
        model: 'pro',
        effort: 'max',
        mode: 'agent',
        permission: 'acceptEdits',
      ));
      expect(find.text('Awaiting approval'), findsWidgets);
      expect(find.text('flutter test test/link/'), findsOneWidget);
      await tester.tap(find.text('Allow once'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();

      expect(kernel.decisions, [ApprovalDecision.allowOnce]);
      expect(remote.interaction, isNull);
      expect(find.text('flutter test test/link/'), findsNothing);
      final suggestion = find.descendant(
        of: find.byType(ReplySuggestionBar),
        matching: find.text('Inspect the result'),
      );
      expect(suggestion, findsOneWidget);
      await tester.tap(suggestion);
      await tester.pump();
      expect(controller.text, 'Inspect the result');
      await tester.tap(suggestion);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(kernel.sent.last.text, 'Inspect the result');
      expect(controller.text, isEmpty);
      expect(find.byType(ReplySuggestionBar), findsNothing);
      expect(clientWorkspace.threads, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      client.desktops.selectHost(null);
      unawaited(host.setDesktopEnabled(false));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('completes and sends the host commands as plain text', (
    tester,
  ) async {
    final composer = await openLinkedDesktop(tester);
    final controller =
        tester.widget<MarkdownEditor>(composer).controller
            as ComposerController;
    Finder inMenu(Finder finder) =>
        find.descendant(of: find.byType(SuggestionMenu), matching: finder);
    const detail = '[task]  Delegate this task to a faster model';
    expect(client.desktops.session!.commands, hasLength(2));

    await _enterDraft(tester, composer, '/');
    expect(find.byType(SuggestionMenu), findsOneWidget);
    expect(inMenu(find.text('Commands')), findsOneWidget);
    expect(inMenu(find.text('/flash-delegate')), findsOneWidget);
    expect(inMenu(find.text('/review')), findsOneWidget);
    expect(inMenu(find.text(detail)), findsOneWidget);

    // Filtering keeps the text around it; a mouse pick swaps only the query
    // and sends nothing.
    await _enterDraft(tester, composer, '看看 /fla');
    expect(inMenu(find.text('/flash-delegate')), findsOneWidget);
    expect(inMenu(find.text('/review')), findsNothing);
    expect(inMenu(find.text(detail)), findsOneWidget);
    await tester.tap(inMenu(find.text('/flash-delegate')));
    await tester.pump();
    expect(controller.plainText, '看看 /flash-delegate ');
    expect(find.byType(ComposerTokenChip), findsOneWidget);
    expect(find.byType(SuggestionMenu), findsNothing);
    expect(kernel.sent, hasLength(1));

    // Enter accepts a command typed from the start; its arguments go as
    // plain text.
    await _enterDraft(tester, composer, '/fla');
    expect(inMenu(find.text('/flash-delegate')), findsOneWidget);
    expect(inMenu(find.text('/review')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(controller.plainText, '/flash-delegate ');
    expect(find.byType(ComposerTokenChip), findsOneWidget);
    expect(find.byType(SuggestionMenu), findsNothing);
    expect(kernel.sent, hasLength(1));

    controller.replace(controller.length, controller.length, '帮我把这个任务做完');
    await tester.pump();
    expect(find.byType(ComposerTokenChip), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(kernel.sent, hasLength(2));
    expect(kernel.sent.last.text, '/flash-delegate 帮我把这个任务做完');
    expect(kernel.sent.last.mentions, isEmpty);
    expect(controller.text, isEmpty);

    await closeLinkedDesktop(tester);
  });

  testWidgets('linked drafts and quotes stay with their conversation', (
    tester,
  ) async {
    late AgentThread other;
    late _ApprovalKernel first;
    final composer = await openLinkedDesktop(
      tester,
      beforePairing: () {
        first = kernel;
        other = workspace.startAgent(workspace.projects.first);
        other.session.attach();
        other.session.send(const ComposerMessage(text: 'Another conversation'));
      },
    );
    ComposerController draft() =>
        tester.widget<MarkdownEditor>(composer).controller
            as ComposerController;
    Future<void> open(AgentThread target) async {
      client.desktops.openSession(WorkspaceBridge.idOf(target));
      await tester.pumpAndSettle();
    }

    await _enterDraft(tester, composer, '解释一下');
    tester.widget<ChatHistoryView>(find.byType(ChatHistoryView)).onQuote!(
      'Already worked here.',
    );
    await tester.pumpAndSettle();
    expect(find.byType(ComposerPastedTextChip), findsOneWidget);
    expect(draft().plainText.trim(), '解释一下 [Quote #1]');
    expect(first.sent, hasLength(1));
    await open(other);
    expect(draft().text, isEmpty);
    await _enterDraft(tester, composer, 'other draft');
    await open(thread);
    expect(draft().plainText.trim(), '解释一下 [Quote #1]');
    expect(find.byType(ComposerPastedTextChip), findsOneWidget);
    await tester.tap(composer);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(first.sent.last.text, startsWith('解释一下 [Quote #1]'));
    expect(first.sent.last.text, contains('Already worked here.'));
    await open(other);
    expect(draft().text, 'other draft');
    await open(thread);
    expect(draft().text, isEmpty);
    await closeLinkedDesktop(tester);
  });

  test(
    'late send confirmation clears only the matching linked draft',
    () async {
      await setUpLinks();
      final link = client.desktops;
      final draft = link.draftFor('one', 's')..edit('original', const []);
      final ack = Completer<void>();
      final sent = draft.send((_) => ack.future);
      final other = link.draftFor('two', 's')..edit('another host', const []);
      expect(link.draftFor('one', 's').sending, isTrue);
      ack.complete();
      await sent;
      expect(link.draftFor('one', 's').text, isEmpty);
      expect(other.text, 'another host');
      final next = Completer<void>();
      final second = other.send((_) => next.future);
      other.edit('changed', const []);
      next.complete();
      await second;
      expect(other.text, 'changed');
      late String failedId;
      await expectLater(
        other.send((id) async {
          failedId = id;
          throw StateError('offline');
        }),
        throwsStateError,
      );
      expect(other.text, 'changed');
      await other.send((id) async => expect(id, failedId));
      expect(other.text, isEmpty);
    },
  );

  Future<void> control(
    WidgetTester tester,
    LogicalKeyboardKey key, {
    bool alt = false,
  }) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (alt) await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(key);
    if (alt) await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
  }

  testWidgets('find searches linked history and returns focus to the draft', (
    tester,
  ) async {
    final composer = await openLinkedDesktop(tester);
    await _enterDraft(tester, composer, 'keep me');
    await control(tester, LogicalKeyboardKey.keyF);
    final bar = find.byType(ChatFindBar);
    expect(bar, findsOneWidget);
    final search = tester.widget<ChatFindBar>(bar).find;
    expect(search.visible, isTrue);
    expect(search.focusNode.hasFocus, isTrue);
    search.text.text = 'Already worked here';
    await tester.pumpAndSettle();
    expect(search.matches, isNotEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(search.visible, isFalse);
    final editor = tester.widget<MarkdownEditor>(composer);
    expect(editor.focusNode!.hasFocus, isTrue);
    expect(editor.controller.text, 'keep me');
    await closeLinkedDesktop(tester);
  });

  testWidgets(
    'linked approval keys allow once or deny without sending the draft',
    (tester) async {
      final composer = await openLinkedDesktop(tester);
      await _enterDraft(tester, composer, 'not sent');
      for (final deny in [false, true]) {
        kernel.ask(
          ApprovalRequest(
            id: 'request-$deny',
            title: 'Allow?',
            toolName: 'Shell',
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pumpAndSettle();
        expect(client.desktops.session!.interaction?['id'], 'request-$deny');
        if (!deny) {
          tester.testTextInput.updateEditingValue(
            const TextEditingValue(
              text: 'not sent',
              selection: TextSelection.collapsed(offset: 8),
              composing: TextRange(start: 4, end: 8),
            ),
          );
          await tester.pump();
          await control(tester, LogicalKeyboardKey.enter);
          expect(kernel.decisions, isEmpty);
          await _enterDraft(tester, composer, 'not sent');
        }
        await control(tester, LogicalKeyboardKey.enter, alt: deny);
        expect(
          kernel.decisions.last,
          deny ? ApprovalDecision.deny : ApprovalDecision.allowOnce,
        );
        await tester.pump(const Duration(milliseconds: 200));
      }
      expect(kernel.decisions, [
        ApprovalDecision.allowOnce,
        ApprovalDecision.deny,
      ]);
      expect(kernel.sent, hasLength(1));
      expect(
        tester.widget<MarkdownEditor>(composer).controller.text,
        'not sent',
      );
      await closeLinkedDesktop(tester);
    },
  );

  testWidgets('commands that arrive late show, update and clear while typed', (
    tester,
  ) async {
    final composer = await openLinkedDesktop(
      tester,
      beforePairing: () => kernel.setCommands(const []),
    );
    final controller =
        tester.widget<MarkdownEditor>(composer).controller as ComposerController;

    Future<void> publish(List<KernelCommand> commands) async {
      final session = client.desktops.session!;
      final previous = session.commands;
      kernel.setCommands(commands);
      await waitForAsync(tester, () => !identical(session.commands, previous));
      await tester.pumpAndSettle();
    }

    await _enterDraft(tester, composer, '/fla');
    expect(controller.text, '/fla');
    expect(find.byType(SuggestionMenu), findsNothing);
    expect(client.desktops.session!.commands, isEmpty);

    const first = KernelCommand(
      'flash-delegate',
      'Delegate this task to a faster model',
      Icons.auto_awesome_outlined,
      argumentHint: '[task]',
    );
    await publish(const [first]);
    expect(client.desktops.session!.commands, hasLength(1));
    expect(find.byType(SuggestionMenu), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(SuggestionMenu),
        matching: find.text('/flash-delegate'),
      ),
      findsOneWidget,
    );
    const oldDetail = '[task]  Delegate this task to a faster model';
    expect(
      find.descendant(
        of: find.byType(SuggestionMenu),
        matching: find.text(oldDetail),
      ),
      findsOneWidget,
    );

    const changed = KernelCommand(
      'flash-delegate',
      'Hand the task to a faster model',
      Icons.auto_awesome_outlined,
      argumentHint: '<task>',
    );
    await publish(const [changed]);
    const newDetail = '<task>  Hand the task to a faster model';
    expect(find.text(oldDetail), findsNothing);
    expect(
      find.descendant(
        of: find.byType(SuggestionMenu),
        matching: find.text(newDetail),
      ),
      findsOneWidget,
    );

    await publish(const []);
    expect(client.desktops.session!.commands, isEmpty);
    expect(find.byType(SuggestionMenu), findsNothing);
    expect(controller.text, '/fla');

    await closeLinkedDesktop(tester);
  });

  testWidgets('slash paths and dismissed menus leave no commands showing', (
    tester,
  ) async {
    final composer = await openLinkedDesktop(tester);
    await _enterDraft(tester, composer, '/usr/bin');
    expect(find.byType(SuggestionMenu), findsNothing);
    await _enterDraft(tester, composer, 'path/fla');
    expect(find.byType(SuggestionMenu), findsNothing);

    await _enterDraft(tester, composer, '/fla');
    expect(find.byType(SuggestionMenu), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(SuggestionMenu), findsNothing);
    // Typing on within the same trigger keeps it dismissed.
    tester.testTextInput.enterText('/flash');
    await tester.pump();
    expect(find.byType(SuggestionMenu), findsNothing);
    // Moving the caret away and back to a new trigger shows it again.
    await _enterDraft(tester, composer, ' /fla');
    expect(find.byType(SuggestionMenu), findsOneWidget);

    // IME composition does not open the menu.
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '/fla',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 0, end: 4),
      ),
    );
    await tester.pump();
    expect(find.byType(SuggestionMenu), findsNothing);

    await closeLinkedDesktop(tester);
  });

  test('a host without commands leaves none, and updates replace or clear', () {
    const flash = LinkCommand(
      name: 'flash-delegate',
      description: 'Delegate this task to a faster model',
      argumentHint: '[task]',
    );
    final session = DesktopSession('s');
    addTearDown(session.dispose);
    void applyJson(Map<String, Object?> extra) {
      session.apply(
        LinkSessionUpdate.fromJson({
          'session': 's',
          'start': 0,
          'count': 0,
          'items': const <Object?>[],
          ...extra,
        }),
      );
    }

    // An older host omits the field: nothing to complete.
    applyJson(const {});
    expect(session.commands, isEmpty);

    applyJson(const {
      'commands': [
        {
          'name': 'flash-delegate',
          'description': 'Delegate this task to a faster model',
          'argumentHint': '[task]',
        },
      ],
    });
    expect(session.commands, [flash]);
    final kept = session.commands;
    // The same commands again keep the same list, as streaming updates do.
    applyJson(const {
      'commands': [
        {
          'name': 'flash-delegate',
          'description': 'Delegate this task to a faster model',
          'argumentHint': '[task]',
        },
      ],
    });
    expect(identical(session.commands, kept), isTrue);

    applyJson(const {'commands': <Object?>[]});
    expect(session.commands, isEmpty);
    applyJson(const {
      'commands': [
        {'name': 'review'},
      ],
    });
    expect(session.commands, [const LinkCommand(name: 'review')]);

    // A whole update from an older host has no field: the commands are gone.
    applyJson(const {});
    expect(session.commands, isEmpty);
  });

  testWidgets('answers and skips agent questions from a linked desktop', (
    tester,
  ) async {
    await setUpLinks(disposeClientWorkspace: false);
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await tester.pumpAndSettle();
    final composer = _linkedComposer();
    await _enterDraft(tester, composer, 'Keep this chat draft');

    Future<void> sync() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
    }

    const request = QuestionRequest(
      id: 'questions',
      title: 'A few choices before continuing',
      questions: [
        Question(
          prompt: 'Which layout?',
          header: 'Layout',
          options: [
            QuestionOption('Compact', preview: 'Option layout preview'),
          ],
          allowOther: false,
        ),
        Question(
          prompt: 'Which targets?',
          options: [QuestionOption('Desktop'), QuestionOption('Web')],
          allowMultiple: true,
          allowOther: false,
        ),
        Question(prompt: 'Any special instructions?', options: []),
      ],
    );
    final panel = find.byType(InteractionPanel);
    Finder inPanel(String label) => find.descendant(
      of: panel,
      matching: find.text(label, findRichText: true),
    );

    kernel.ask(request);
    await sync();
    expect(find.text(request.title), findsOneWidget);
    expect(inPanel('Option layout preview'), findsOneWidget);
    expect(inPanel('Other'), findsNothing);
    await tester.tap(inPanel('Compact'));
    await tester.pumpAndSettle();
    await tester.tap(inPanel('Desktop'));
    await tester.pump();
    await tester.tap(inPanel('Web'));
    await tester.pump();
    await tester.tap(inPanel('Next'));
    await tester.pumpAndSettle();
    await tester.tap(inPanel('Other'));
    await tester.pumpAndSettle();
    final answerField = find.widgetWithText(TextField, 'Type your answer');
    const custom = 'Preserve the existing settings';
    await tester.enterText(answerField, custom);

    hostPlatform.node!.connections.last.close();
    await sync();
    expect(client.desktops.connected, isFalse);
    await tester.tap(inPanel('Submit'), warnIfMissed: false);
    await sync();
    expect(kernel.questionAnswers, isEmpty);

    client.desktops.reconnect();
    await waitForAsync(tester, () => client.desktops.session?.ready == true);
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(answerField).controller!.text, custom);
    await tester.tap(inPanel('Submit'));
    await sync();

    expect(kernel.questionAnswers.single.picks, [
      ['Compact'],
      ['Desktop', 'Web'],
      ['Preserve the existing settings'],
    ]);
    expect(thread.session.pendingInteraction, isNull);
    expect(panel, findsNothing);
    expect(
      (tester.widget<MarkdownEditor>(composer).controller as ComposerController)
          .text,
      'Keep this chat draft',
    );

    kernel.ask(request);
    await sync();
    await tester.tap(inPanel('Skip'));
    await sync();
    expect(kernel.questionAnswers, hasLength(2));
    expect(kernel.questionAnswers.last.skipped, isTrue);
    expect(panel, findsNothing);
    expect(kernel.sent, hasLength(1));

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('shows the host checkout in the footer and refreshes it', (
    tester,
  ) async {
    final temp = Directory.systemTemp.createTempSync('bao-link-branch-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final root = p.join(temp.path, 'repo');
    final git = p.join(root, '.git');
    final worktree = p.join(temp.path, 'review');
    final worktreeGit = p.join(git, 'worktrees', 'review');
    File write(List<String> components, String content) {
      final file = File(p.joinAll(components))..createSync(recursive: true);
      file.writeAsStringSync(content);
      return file;
    }

    final mainHead = write([git, 'HEAD'], 'ref: refs/heads/host-main\n');
    final worktreeHead = write([
      worktreeGit,
      'HEAD',
    ], 'ref: refs/heads/topic/review\n');
    final dotGit = write([worktree, '.git'], 'gitdir: $worktreeGit\n');
    write([worktreeGit, 'gitdir'], '${dotGit.path}\n');
    write([worktreeGit, 'commondir'], '../..\n');

    await setUpLinks(
      disposeClientWorkspace: false,
      projects: [Project('Repo', root)],
    );
    hostPlatform.readSessionBranch = IoLinkPlatform().sessionBranchOf;
    await tester.pump();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(thread.title));
    await tester.pumpAndSettle();
    final composer = _linkedComposer();
    expect(find.text('host-main'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('host-main')).dy,
      greaterThan(tester.getBottomLeft(composer).dy),
    );
    expect(find.text('Running on Studio'), findsOneWidget);

    kernel.reportWorkPath(p.join(worktree, 'src'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('topic/review'), findsOneWidget);
    expect(find.text('host-main'), findsNothing);

    // HEAD changes outside the app, with no new chat events.
    worktreeHead.writeAsStringSync('ref: refs/heads/topic/updated\n');
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('topic/updated'), findsOneWidget);
    expect(find.text('topic/review'), findsNothing);

    worktreeHead.writeAsStringSync(
      'abcdef0123456789abcdef0123456789abcdef01\n',
    );
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('abcdef0'), findsOneWidget);

    kernel.reportWorkPath(p.join(root, 'src'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('host-main'), findsOneWidget);
    mainHead.deleteSync();
    await tester.pump(const Duration(seconds: 3));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('host-main'), findsNothing);
    expect(find.text('Running on Studio'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('Windows pastes and sends images to a linked conversation', (
    tester,
  ) async {
    await setUpLinks(disposeClientWorkspace: false, acceptsImages: true);
    await tester.pump();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(thread.title));
    await tester.pumpAndSettle();
    expect(client.desktops.session?.acceptsImages, isTrue);
    final composer = _linkedComposer();
    final controller =
        (tester.widget<MarkdownEditor>(composer).controller
            as ComposerController);
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNgYAAAAAMAASsJTYQAAAAASUVORK5CYII=',
    );
    var picture = false;
    List<Map<String, Object?>>? pictures;
    String? clipboardText = 'pasted text';
    final messenger = tester.binding.defaultBinaryMessenger;
    const window = MethodChannel('baocode/window');
    messenger.setMockMethodCallHandler(
      window,
      (call) async => switch (call.method) {
        'canPaste' => picture || pictures != null || clipboardText != null,
        'showContextMenu' => 'paste',
        'readPasteboardImages' =>
          pictures ??
              [
                if (picture)
                  {'bytes': png, 'type': 'image/png', 'name': 'screenshot.png'},
              ],
        _ => null,
      },
    );
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => switch (call.method) {
        'Clipboard.getData' =>
          clipboardText == null ? null : {'text': clipboardText},
        'Clipboard.hasStrings' => {'value': clipboardText != null},
        _ => null,
      },
    );
    addTearDown(() {
      messenger.setMockMethodCallHandler(window, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });

    Future<void> ctrlV() async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    Finder draftImage(String name) => find.descendant(
      of: composer,
      matching: find.byWidgetPredicate(
        (widget) => widget is ComposerImageChip && widget.image?.name == name,
      ),
    );
    Future<void> backspaceImage() async {
      controller.selection = TextSelection.collapsed(
        offset: controller.embeds.single.end,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pumpAndSettle();
    }

    await tester.tap(composer);
    await ctrlV();
    expect(controller.text, 'pasted text');
    final attachment = draftImage('screenshot.png');
    expect(attachment, findsNothing);

    picture = true;
    clipboardText = null;
    await ctrlV();
    await waitForAsync(tester, () => attachment.evaluate().isNotEmpty);
    expect(controller.plainText.trim(), 'pasted text [Image #1]');
    expect(kernel.sent, hasLength(1)); // Pasting drafts, not sends.
    await backspaceImage();
    expect(attachment, findsNothing);
    expect(controller.undo(), isTrue);
    await tester.pump();
    expect(attachment, findsOneWidget);

    await _enterDraft(tester, composer, '');
    final mouse = await tester.createGesture(
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await mouse.down(tester.getCenter(composer));
    await mouse.up();
    await tester.pumpAndSettle();
    await waitForAsync(tester, () => attachment.evaluate().isNotEmpty);
    expect(controller.embeds, hasLength(1));
    expect(tester.widget<MarkdownEditor>(composer).focusNode?.hasFocus, isTrue);
    expect(thread.session.canSend, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await waitForAsync(tester, () => kernel.sent.length == 2);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();

    final turn = kernel.sent.last;
    expect(turn.text, '[Image #1]');
    expect(turn.images.single.number, 1);
    expect(turn.images.single.name, 'screenshot.png');
    expect(turn.images.single.mediaType, 'image/png');
    expect(turn.images.single.bytes, png);
    expect(attachment, findsNothing);
    expect(client.desktops.session?.acceptsImages, isTrue);

    // A rejected send must leave the image at its place in the draft.
    const prefix = '看这里 🖼';
    await _enterDraft(tester, composer, '$prefix继续说');
    controller.selection = TextSelection.collapsed(offset: prefix.length);
    await ctrlV();
    await waitForAsync(tester, () => attachment.evaluate().isNotEmpty);
    final draftText = controller.plainText;
    expect(draftText, matches(RegExp(r'^看这里 🖼 \[Image #\d+\] 继续说$')));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    final sendError = find.text('Message not confirmed. Try sending it again.');
    await waitForAsync(tester, () => sendError.evaluate().isNotEmpty);
    expect(kernel.sent, hasLength(2));
    expect(controller.plainText, draftText);
    expect(attachment, findsOneWidget);

    await tester.tap(find.text('Allow once'));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    await tester.tap(composer);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await waitForAsync(tester, () => kernel.sent.length == 3);
    await tester.pumpAndSettle();
    expect(kernel.sent.last.text, '$prefix [Image #2] 继续说');
    expect(kernel.sent.last.images.single.bytes, png);
    expect(controller.text, isEmpty);
    expect(attachment, findsNothing);

    // The host's agent switched to one without pictures after one was
    // pasted: the draft waits for it to be removed.
    final view = find.ancestor(
      of: composer,
      matching: find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == '_DesktopSessionView',
      ),
    );
    final remote = client.desktops.session!;
    await ctrlV();
    await waitForAsync(tester, () => attachment.evaluate().isNotEmpty);
    remote.acceptsImages = false;
    tester.element(view).markNeedsBuild();
    await tester.pump();
    final refused = find.text(
      "The agent on the connected computer doesn't accept images. "
      'Remove them to send.',
    );
    expect(refused, findsOneWidget);
    await tester.tap(composer);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump(const Duration(milliseconds: 200));
    expect(kernel.sent, hasLength(3));
    expect(attachment, findsOneWidget);
    await backspaceImage();
    expect(refused, findsNothing);
    remote.acceptsImages = true;
    tester.element(view).markNeedsBuild();
    await tester.pump();

    // A message's pictures go in one request: what would pass its limit
    // is left out.
    final big = Uint8List(3000000)..setAll(0, png);
    pictures = [
      for (var i = 1; i <= 3; i++)
        {'bytes': big, 'type': 'image/png', 'name': 'big-$i.png'},
    ];
    await tester.tap(composer);
    await ctrlV();
    final tooLarge = find.text(
      'Images sent to the connected computer can total at most 8 MB per '
      "message. Some weren't attached.",
    );
    await waitForAsync(tester, () => tooLarge.evaluate().isNotEmpty);
    expect(draftImage('big-1.png'), findsOneWidget);
    expect(draftImage('big-2.png'), findsOneWidget);
    expect(draftImage('big-3.png'), findsNothing);
    await expectLater(
      client.desktops.send(
        remote,
        'Too much',
        'too-much',
        suggestReplies: false,
        images: [
          for (var i = 0; i < 2; i++)
            ImageAttachment(
              bytes: Uint8List(LinkLimits.sendImages ~/ 2 + 1),
              mediaType: 'image/png',
            ),
        ],
      ),
      throwsA(isA<LinkRemoteException>()),
    );
    expect(kernel.sent, hasLength(3));

    // Switch away and reopen with fresh editor state. Retain the actual
    // picture data, not just the placeholders and their positions.
    final before = controller.plainText;
    final other = workspace.startAgent(workspace.projects.first);
    other.session.attach();
    other.session.send(const ComposerMessage(text: 'Another conversation'));
    await tester.pump(const Duration(milliseconds: 200));
    client.desktops.openSession(WorkspaceBridge.idOf(other));
    await tester.pumpAndSettle();
    expect(draftImage('big-1.png'), findsNothing);
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await tester.pumpAndSettle();
    final restored =
        tester.widget<MarkdownEditor>(composer).controller
            as ComposerController;
    expect(restored, isNot(same(controller)));
    expect(restored.plainText, before);
    expect(draftImage('big-1.png'), findsOneWidget);
    expect(draftImage('big-2.png'), findsOneWidget);

    await closeLinkedDesktop(tester);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  test('linked host renumbers in-place image references and appends unplaced images', () async {
    await setUpLinks(acceptsImages: true);
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await _until(
      () => client.desktops.session?.ready == true,
      'linked chat ready',
    );

    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNgYAAAAAMAASsJTYQAAAAASUVORK5CYII=',
    );
    await client.desktops.send(
      client.desktops.session!,
      '[Image #8] 看这里 🖼 [Image #4]，再看 [Image #8]。',
      'with-image-positions',
      suggestReplies: false,
      images: [
        for (final (name, number) in [('one', 8), ('two', 4), ('legacy', null)])
          ImageAttachment(
            bytes: png,
            mediaType: 'image/png',
            name: name,
            number: number,
          ),
      ],
    );
    final sent = kernel.sent.last;
    expect(
      sent.text,
      '[Image #1] 看这里 🖼 [Image #2]，再看 [Image #1]。\n[Image #3]',
    );
    expect(sent.images.map((image) => (image.name, image.number)), [
      ('one', 1),
      ('two', 2),
      ('legacy', 3),
    ]);
  });

  testWidgets(
    'mentions host conversations and stashes without importing note bodies into the menu',
    (tester) async {
      final originalStore = StashStore.current;
      final notes = StashStore.current = StashStore(MemoryStashDisk());
      addTearDown(() {
        StashStore.current = originalStore;
        notes.dispose();
      });
      final note = await notes.create(
        body: 'ChecklistLink\n\nPrivate note body',
      );
      late _ApprovalKernel first;
      final composer = await openLinkedDesktop(
        tester,
        beforePairing: () {
          first = kernel;
          first.sessionId = 'current-session';
          final other = workspace.startAgent(workspace.projects.first);
          other.session.attach();
          other.session.send(const ComposerMessage(text: 'Previous question'));
          kernel.sessionId = 'host-session';
          workspace.rename(other, 'OtherTopicLink');
        },
      );
      final links = client.desktops;
      final current = links.session!;
      final suggestions = await links.chatMentions(current);
      expect(suggestions.toString(), isNot(contains('Private note body')));
      expect(suggestions.toString(), isNot(contains('current-session')));
      expect(suggestions.toString(), contains('host-session'));
      await expectLater(
        links.send(
          current,
          '[Stash #999]',
          'missing-stash',
          suggestReplies: false,
          stashes: [999],
        ),
        throwsA(isA<LinkRemoteException>()),
      );
      expect(first.sent, hasLength(1));
      final controller =
          tester.widget<MarkdownEditor>(composer).controller
              as ComposerController;
      await _enterDraft(tester, composer, '@OtherTopic');
      Future<void> accept() async {
        await tester.pump(const Duration(milliseconds: 100));
        await waitForAsync(
          tester,
          () => find.byType(SuggestionMenu).evaluate().isNotEmpty,
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
      }

      await accept();
      expect(
        controller.plainText,
        contains('[Session host-session: OtherTopicLink]'),
      );
      controller.replace(controller.length, controller.length, '@Checklist');
      await accept();
      expect(controller.plainText, contains('[Stash #${note.id}]'));
      expect(controller.text, isNot(contains('Private note body')));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(first.sent.last.text, contains('Private note body'));
      expect(
        first.sent.last.text,
        contains('[Session host-session: OtherTopicLink]'),
      );
      expect(first.sent.last.mentions, isEmpty);
      await closeLinkedDesktop(tester);
    },
  );

  testWidgets(
    'linked goal follows the host and changes without sending the draft',
    (tester) async {
      final composer = await openLinkedDesktop(
        tester,
        beforePairing: () {
          kernel.setCommands(const [
            KernelCommand('goal', 'Set goal', Icons.flag),
          ]);
          kernel.reportGoal(
            const KernelGoal('Initial goal', checks: 2, lastReason: 'Not yet'),
          );
        },
      );
      await _enterDraft(tester, composer, 'keep this');
      final panel = tester.widget<GoalPanel>(find.byType(GoalPanel));
      expect(panel.goal.checks, 2);
      expect(panel.goal.lastReason, 'Not yet');
      panel.onSet!('New condition');
      await tester.pumpAndSettle();
      expect(kernel.sent.last.text, '/goal New condition');
      expect(kernel.sent.last.now, isTrue);
      expect(
        tester.widget<MarkdownEditor>(composer).controller.text,
        'keep this',
      );
      kernel.reportGoal(null);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.byType(GoalPanel), findsNothing);
      await closeLinkedDesktop(tester);
    },
  );

  testWidgets(
    'linked clear goal sends the immediate command only while supported',
    (tester) async {
      await openLinkedDesktop(
        tester,
        beforePairing: () {
          kernel.reportGoal(const KernelGoal('Running goal'));
        },
      );
      GoalPanel panel() => tester.widget<GoalPanel>(find.byType(GoalPanel));
      expect(panel().onClear, isNull);
      kernel.setCommands(const [KernelCommand('goal', 'Set goal', Icons.flag)]);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      panel().onClear!();
      await tester.pumpAndSettle();
      expect(kernel.sent.last.text, '/goal clear');
      expect(kernel.sent.last.now, isTrue);
      await closeLinkedDesktop(tester);
    },
  );

  testWidgets('linked subagent history opens nested reports and goes back', (
    tester,
  ) async {
    const nested = AgentItem(
      id: 'child',
      description: 'Nested job',
      prompt: 'Nested prompt',
      status: CommandStatus.succeeded,
      result: 'Nested conclusion',
    );
    const agent = AgentItem(
      id: 'parent',
      description: 'Outer job',
      prompt: 'Outer prompt',
      children: [nested],
      status: CommandStatus.succeeded,
    );
    final composer = await openLinkedDesktop(
      tester,
      beforePairing: () => kernel.reportAgent(agent),
    );
    await _enterDraft(tester, composer, 'before opening');
    ChatHistoryView history() =>
        tester.widget<ChatHistoryView>(find.byType(ChatHistoryView));
    void openChild() {
      final feed = history().feed;
      history().onOpenAgent!(
        [for (var i = 0; i < feed.itemCount; i++) feed.itemAt(i)]
            .whereType<AgentItem>()
            .single,
      );
    }

    openChild();
    await tester.pumpAndSettle();
    expect(tester.widget<SubagentHeader>(find.byType(SubagentHeader)).trail, [
      'Outer job',
    ]);
    expect(history().feed.canEditMessages, isFalse);
    openChild();
    await tester.pumpAndSettle();
    expect(tester.widget<SubagentHeader>(find.byType(SubagentHeader)).trail, [
      'Outer job',
      'Nested job',
    ]);
    expect(
      (history().feed.itemAt(1) as AssistantTextItem).text,
      'Nested conclusion',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.widget<SubagentHeader>(find.byType(SubagentHeader)).trail, [
      'Outer job',
    ]);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(SubagentHeader), findsNothing);
    expect(
      tester.widget<MarkdownEditor>(composer).controller.text,
      'before opening',
    );
    await closeLinkedDesktop(tester);
  });

  testWidgets('linked desktops show and manage messages queued while working', (
    tester,
  ) async {
    final previous = QueuedMessages.current;
    addTearDown(() => QueuedMessages.current = previous);
    QueuedMessages.current = () => QueuedMessages.afterTurn;
    final cli = FakeCli(
      answers: {
        'cancel_async_message': {'cancelled': true},
      },
    );
    late final KernelDescriptor descriptor;
    descriptor = KernelDescriptor(
      id: 'claude-code',
      label: 'Claude Code',
      icon: Icons.bolt,
      description: '',
      create: (context) =>
          ClaudeCodeKernel(descriptor, context, start: (_) async => cli),
    );
    await setUpLinks(disposeClientWorkspace: false, hostKernel: descriptor);
    await tester.pump();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(thread.title));
    await tester.pumpAndSettle();
    final remote = client.desktops.session!;
    expect(remote.isStreaming, isTrue);
    expect(client.desktops.supportsQueueActions, isTrue);

    final composer = _linkedComposer();
    final panel = find.byType(QueuePanel);
    Finder button(IconData icon) =>
        find.descendant(of: panel, matching: find.byIcon(icon));
    List<String> queued() => [for (final (_, item) in remote.queued) item.text];
    List<String> prompts() => [
      for (var i = 0; i < remote.itemCount; i++)
        if (remote.itemAt(i) case UserMessageItem(:final text)) text,
    ];
    Future<void> sync() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
    }

    Future<void> send(String text) async {
      await _enterDraft(tester, composer, text);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await sync();
    }

    void takeUp(String id) => cli.push({
      'type': 'command_lifecycle',
      'command_uuid': id,
      'state': 'started',
    });

    expect(panel, findsNothing);
    await send('Queued from the laptop');
    thread.session.send(const ComposerMessage(text: 'Queued on the host'));
    await send('Another from the laptop');
    expect(find.text('3 queued'), findsOneWidget);
    expect(queued(), [
      'Queued from the laptop',
      'Queued on the host',
      'Another from the laptop',
    ]);
    expect(prompts(), ['Work before pairing']);
    expect(cli.users.last['priority'], 'later');

    expect(client.desktops.supportsQueueHold, isTrue);
    await tester.tap(button(Codicons.debugPause).last);
    await sync();
    expect(remote.queued.last.$2.held, isTrue);
    expect(thread.session.queued.last.$2.held, isTrue);
    final heldId = remote.queued.last.$1;
    await client.desktops.editQueued(remote, heldId, 'Edited while held');
    await sync();
    expect(remote.queued.last.$2.held, isTrue);
    expect(queued().last, 'Edited while held');
    await client.desktops.editQueued(remote, heldId, 'Another from the laptop');
    await sync();
    await tester.tap(button(Codicons.play));
    await sync();
    expect(remote.queued.last.$2.held, isFalse);
    expect(remote.queued.last.$1, isNot(heldId));
    expect(thread.session.queued.last.$2.held, isFalse);

    final drag = await tester.startGesture(
      tester.getCenter(find.text('Another from the laptop')),
    );
    await tester.pump(const Duration(milliseconds: 600));
    await drag.moveBy(const Offset(0, -15));
    await tester.pump();
    await drag.moveBy(const Offset(0, -15));
    await tester.pump();
    await drag.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await sync();
    expect(queued(), [
      'Queued from the laptop',
      'Another from the laptop',
      'Queued on the host',
    ]);
    // Editing leaves the original queued until confirmed and keeps the
    // separate unsent draft intact. It is restored ahead of the same waiter.
    await _enterDraft(tester, composer, 'saved draft');
    final oldId = remote.queued[1].$1;
    await tester.tap(button(Codicons.edit).at(1));
    await sync();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await sync();
    expect(remote.queued[1].$1, oldId);
    expect(
      tester.widget<MarkdownEditor>(composer).controller.text,
      'saved draft',
    );
    await tester.tap(button(Codicons.edit).at(1));
    await sync();
    expect(queued()[1], 'Another from the laptop');
    final editor = find.byType(MarkdownEditor).last;
    await _enterDraft(tester, editor, 'Revised from the laptop');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await sync();
    await sync();
    expect(queued(), [
      'Queued from the laptop',
      'Revised from the laptop',
      'Queued on the host',
    ]);
    expect(
      tester.widget<MarkdownEditor>(composer).controller.text,
      'saved draft',
    );
    await expectLater(
      client.desktops.editQueued(remote, oldId, 'too late'),
      throwsA(isA<LinkRemoteException>()),
    );
    await tester.tap(button(Codicons.trash).last);
    await sync();
    expect(queued(), ['Queued from the laptop', 'Revised from the laptop']);

    final first = remote.queued.first.$1;
    await tester.tap(button(Codicons.arrowUp).first);
    await sync();
    expect(cli.requests('interrupt'), hasLength(1));
    takeUp(first);
    await sync();
    expect(queued(), ['Revised from the laptop']);
    expect(prompts(), ['Work before pairing', 'Queued from the laptop']);

    cli.push({'type': 'result', 'subtype': 'success', 'is_error': false});
    takeUp(remote.queued.single.$1);
    await sync();
    expect(panel, findsNothing);
    expect(remote.isStreaming, isTrue);
    expect(prompts().last, 'Revised from the laptop');

    // The host's setting inserts the next message before the active turn ends.
    QueuedMessages.current = () => QueuedMessages.duringTurn;
    await send('Add this to the current task');
    expect(queued(), ['Add this to the current task']);
    expect(cli.users.last['priority'], 'next');
    takeUp(remote.queued.single.$1);
    await sync();
    expect(panel, findsNothing);
    expect(remote.isStreaming, isTrue);
    expect(cli.requests('interrupt'), hasLength(1));
    expect(
      prompts().where((text) => text == 'Add this to the current task'),
      hasLength(1),
    );
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is UserMessageBubble &&
            widget.text == 'Add this to the current task',
      ),
      findsWidgets, // The live header also shows a sticky copy of the bubble.
    );

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('a desktop favorite switches back to its session and draft; '
      'All keeps it open', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final composer = await openLinkedDesktop(tester);
    final link = client.desktops;
    final id = link.host!.id;
    final session = link.session!.id;
    await _enterDraft(tester, composer, 'unfinished');
    Finder sidebar(Finder finder) =>
        find.descendant(of: find.byType(Sidebar), matching: finder);
    await tester.tap(sidebar(find.text('Studio')).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Codicons.starEmpty));
    await tester.pumpAndSettle();
    expect(clientWorkspace.favoriteHosts, {'desktop:$id'});
    expect(link.session?.id, session);
    expect(find.byIcon(Codicons.starFull), findsOneWidget);
    await tester.tapAt(const Offset(800, 400));
    await tester.pumpAndSettle();
    // The compact buttons use icons but retain the same accessible labels.
    await tester.tap(sidebar(find.bySemanticsLabel('All')));
    await tester.pumpAndSettle();
    expect(link.filteredHost, isNull);
    expect(link.session?.id, session);
    expect(clientWorkspace.sidebarAllSelected, isTrue);
    await tester.tap(sidebar(find.text('Studio')).first);
    await tester.pumpAndSettle();
    expect(link.filteredHost?.id, id);
    await tester.tap(sidebar(find.bySemanticsLabel('This Computer')));
    await tester.pumpAndSettle();
    expect(link.host, isNull);
    expect(clientWorkspace.sidebarAllSelected, isFalse);
    expect(link.isConnected(id), isFalse);
    await tester.tap(sidebar(find.text('Studio')).first);
    await tester.pumpAndSettle();
    expect(link.filteredHost?.id, id);
    expect(link.session?.id, session);
    await waitForAsync(tester, () => link.session?.ready == true);
    await tester.pumpAndSettle();
    expect(link.draftFor(id, session).text, 'unfinished');
    expect(tester.widget<MarkdownEditor>(composer).controller.text, 'unfinished');
    await link.forget(id);
    await tester.pumpAndSettle();
    expect(clientWorkspace.favoriteHosts, isEmpty);
    await closeLinkedDesktop(tester);
  });

  testWidgets('clears linked unread only after the conversation is shown', (
    tester,
  ) async {
    await setUpLinks(disposeClientWorkspace: false);
    workspace.windowActive = false;
    kernel.reportReply('Unread before opening');
    await tester.pump();
    expect(thread.status, ThreadStatus.unread);

    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    clientWorkspace.sidebarAllHosts = true;
    client.desktops.selectHost(null);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    final title = find.descendant(
      of: find.byType(Sidebar),
      matching: find.text(thread.title),
    );
    final unread = find.descendant(
      of: find.byType(Sidebar),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is StatusIndicator && widget.status == ThreadStatus.unread,
      ),
    );
    expect(title, findsOneWidget);
    expect(
      client.desktops.stateOf(pairing.host.id)?.sessions.single.unread,
      isTrue,
    );
    expect(unread, findsOneWidget);
    final updatedAt = thread.updatedAt;
    await tester.tap(title);
    // Let the history load with the viewing computer in the background.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    addTearDown(
      () => tester.binding.handleAppLifecycleStateChanged(
        AppLifecycleState.resumed,
      ),
    );
    await tester.pumpAndSettle();
    expect(client.desktops.session?.ready, isTrue);
    expect(thread.status, ThreadStatus.unread);
    expect(unread, findsOneWidget);

    Future<void> syncReadState() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
    }

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await syncReadState();
    expect(thread.status, ThreadStatus.idle);
    expect(thread.updatedAt, updatedAt);
    expect(unread, findsNothing);

    kernel.reportReply('A new reply while reading');
    await syncReadState();
    await syncReadState();
    expect(
      find.text('A new reply while reading', findRichText: true),
      findsOneWidget,
    );
    expect(thread.status, ThreadStatus.idle);
    expect(unread, findsNothing);

    client.desktops.selectHost(null);
    await tester.pumpAndSettle();
    kernel.reportReply('A reply after leaving');
    await syncReadState();
    expect(thread.status, ThreadStatus.unread);
    expect(unread, findsOneWidget);

    clientWorkspace.sidebarAllHosts = false;
    await tester.pumpWidget(const SizedBox.shrink());
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('shows the linked conversation’s live context usage', (
    tester,
  ) async {
    await setUpLinks(disposeClientWorkspace: false);
    kernel.reportContext(
      const ContextUsage(
        window: 200000,
        used: 36000,
        segments: [
          ContextSegment('System prompt', 6000),
          ContextSegment('Messages', 30000),
        ],
        detail: ContextDetail(autoCompactAt: 160000),
      ),
    );
    await tester.pump();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(thread.title));
    await tester.pumpAndSettle();

    final meter = find.byType(ContextMeter);
    final panel = find.byType(ContextUsagePanel);
    expect(find.text('36K / 200K'), findsOneWidget);
    expect(panel, findsNothing);
    await tester.tap(meter);
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    expect(find.text('System prompt'), findsOneWidget);
    expect(
      find.descendant(of: panel, matching: find.text('Conversation')),
      findsOneWidget,
    );
    expect(find.textContaining('124.0k to auto-compact'), findsOneWidget);
    expect(find.text('Compact context'), findsNothing);

    kernel.reportContext(const ContextUsage(window: 200000, used: 86000));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('86K / 200K'), findsOneWidget);
    expect(find.textContaining('86.0k / 200.0k tokens · 43%'), findsOneWidget);
    expect(find.text('System prompt'), findsNothing);
    kernel.setCommands(const [
      KernelCommand('compact', 'Summarize', Icons.compress),
    ]);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Compact context'));
    await tester.pumpAndSettle();
    expect(kernel.sent.last.text, '/compact');
    await tester.tap(
      find.descendant(of: panel, matching: find.byTooltip('Close')),
    );
    await tester.pumpAndSettle();
    expect(panel, findsNothing);

    expect(
      await client.desktops.createSession(
        client.desktops.state!.projects.single,
      ),
      isTrue,
    );
    await tester.pumpAndSettle();
    expect(meter, findsNothing);
    expect(panel, findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('previews hosted message links and opens at the cited lines', (
    tester,
  ) async {
    // Room for the side panel beside the conversation.
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('bao-link-preview-');
    addTearDown(() => root.deleteSync(recursive: true));
    final file = File('${root.path}/docs/notes.txt')
      ..createSync(recursive: true);
    file.writeAsStringSync(
      List.generate(100, (index) => 'Studio file line ${index + 1}').join('\n'),
    );
    final image = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    );
    File('${root.path}/docs/preview.png').writeAsBytesSync(image);
    await setUpLinks(
      disposeClientWorkspace: false,
      projects: [Project('BaoCode', root.path)],
    );
    kernel.reportReply(
      'See [the hosted notes](docs/notes.txt#L82-L83) and `docs/notes.txt:3`. '
      '[Not on this computer](local:/docs/notes.txt).\n\n'
      '![Hosted picture](docs/preview.png)',
    );
    await tester.pump();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(thread.title));
    await tester.pumpAndSettle();

    TapGestureRecognizer? linkInChat(String text) {
      TapGestureRecognizer? found;
      for (final paragraph in tester.widgetList<RichText>(
        find.byType(RichText),
      )) {
        paragraph.text.visitChildren((span) {
          if (span
              case TextSpan(
                text: final label?,
                recognizer: final TapGestureRecognizer tap,
              )
              when label.trim() == text) {
            found = tap;
          }
          return found == null;
        });
        if (found != null) break;
      }
      return found;
    }

    // The host lets its project's files be browsed: they open in the side
    // panel, as a local conversation's, only looked at.
    final preview = find.byType(FilePreview);
    FileOpenRequest shown() => tester.widget<FilePreview>(preview).request;
    expect(linkInChat('Not on this computer'), isNull);
    linkInChat('the hosted notes')!.onTap!();
    final line82 = find.textContaining(
      'Studio file line 82',
      findRichText: true,
    );
    await waitForAsync(tester, () => line82.evaluate().isNotEmpty);
    expect(shown().range, const FileLineRange(82, 83));
    expect(shown().readOnly, isTrue);
    expect(shown().path, p.join(root.path, 'docs', 'notes.txt'));

    await waitForAsync(tester, () => linkInChat('docs/notes.txt:3') != null);
    linkInChat('docs/notes.txt:3')!.onTap!();
    await waitForAsync(tester, () => shown().range == const FileLineRange(3));
    // Scrolled back up to it.
    final line3 = find.textContaining(
      RegExp(r'Studio file line 3$'),
      findRichText: true,
    );
    await waitForAsync(tester, () => line3.evaluate().isNotEmpty);

    await tester.tap(find.text('[Hosted picture]'));
    final picture = find.byWidgetPredicate(
      (widget) => widget is Image && widget.image is MemoryImage,
    );
    await waitForAsync(tester, () => picture.evaluate().isNotEmpty);
    expect((tester.widget<Image>(picture).image as MemoryImage).bytes, image);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('renders linked Markdown and opens HTML only on request', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('bao-link-formats-');
    addTearDown(() => root.deleteSync(recursive: true));
    final hostRoot = Directory('${root.path}/host')..createSync();
    final viewerData = DataDirectory('${root.path}/viewer');
    final previous = DataDirectory.current;
    DataDirectory.current = viewerData;
    addTearDown(() => DataDirectory.current = previous);
    const markdown = '# Rendered heading\n\nA paragraph with **bold** text.';
    const html = '<!doctype html><h1>网页预览</h1>';
    File('${hostRoot.path}/README.MARKDOWN').writeAsStringSync(markdown);
    File('${hostRoot.path}/report.HTM').writeAsStringSync(html);

    await setUpLinks(projects: [Project('Fixture', hostRoot.path)]);
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    await tester.pumpAndSettle();
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await tester.pumpAndSettle();

    final opened = <String>[];
    var launchSucceeds = true;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DesktopFileLinks(
            link: client.desktops,
            session: client.desktops.session!,
            project: client.desktops.state!.projects.single,
            openBrowser: (path) async {
              opened.add(path);
              return launchSucceeds;
            },
            child: Builder(
              builder: (context) {
                final files = FileOpenScope.find(context)!;
                return Column(
                  children: [
                    TextButton(
                      onPressed: () =>
                          files.openLink(const FileLink('README.MARKDOWN')),
                      child: const Text('Read Markdown'),
                    ),
                    TextButton(
                      onPressed: () => files.openLink(
                        const FileLink('README.MARKDOWN', FileLineRange(3)),
                      ),
                      child: const Text('Cite Markdown'),
                    ),
                    TextButton(
                      onPressed: () =>
                          files.openLink(const FileLink('report.HTM')),
                      child: const Text('Read HTML'),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );

    final preview = find.byType(TextPreview);
    final rendered = find.byType(MarkdownView);
    final source = find.text('A paragraph with **bold** text.');
    await tester.tap(find.text('Read Markdown'));
    await waitForAsync(tester, () => preview.evaluate().isNotEmpty);
    expect(rendered, findsOneWidget);
    expect(find.text('Rendered heading', findRichText: true), findsOneWidget);
    expect(source, findsNothing);
    await tester.tap(find.text('Source'));
    await tester.pumpAndSettle();
    expect(rendered, findsNothing);
    expect(source, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Cite Markdown'));
    await waitForAsync(tester, () => preview.evaluate().isNotEmpty);
    expect(rendered, findsNothing);
    expect(source.hitTestable(), findsOneWidget);
    expect(tester.widget<TextPreview>(preview).range, const FileLineRange(3));
    await tester.tap(find.text('Preview'));
    await tester.pumpAndSettle();
    expect(rendered, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Read HTML'));
    await waitForAsync(tester, () => preview.evaluate().isNotEmpty);
    expect(opened, isEmpty);
    expect(find.text(html), findsOneWidget);
    final browser = find.text('Open in Browser');
    await tester.tap(browser);
    await tester.pumpAndSettle();
    final local = File(opened.single);
    expect(local.parent.parent.parent.path, viewerData.cacheDir);
    expect(local.uri.pathSegments.last, 'preview.html');
    expect(local.readAsBytesSync(), [0xef, 0xbb, 0xbf, ...utf8.encode(html)]);

    launchSucceeds = false;
    await tester.tap(browser);
    await tester.pumpAndSettle();
    expect(
      find.text('Unable to open this HTML file in the browser.'),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text(html).hitTestable(), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('previews files outside the project and downloads the rest', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('bao-link-download-');
    addTearDown(() => root.deleteSync(recursive: true));
    final hostRoot = Directory('${root.path}/host')..createSync();
    final elsewhere = Directory('${root.path}/elsewhere')..createSync();
    final downloads = '${root.path}/downloads';
    const apk = [0x50, 0x4b, 0x03, 0x04, 0, 1, 2, 3];
    File('${hostRoot.path}/app.apk').writeAsBytesSync(apk);
    final log = File('${elsewhere.path}/build.log')
      ..writeAsStringSync('Built outside the project');

    await setUpLinks(projects: [Project('Fixture', hostRoot.path)]);
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    await tester.pumpAndSettle();
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await tester.pumpAndSettle();
    expect(client.desktops.supportsProjectFiles, isTrue);

    final opened = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DesktopFileLinks(
            link: client.desktops,
            session: client.desktops.session!,
            project: client.desktops.state!.projects.single,
            openFile: (path) async {
              opened.add(path);
              return true;
            },
            downloads: downloads,
            child: Builder(
              builder: (context) {
                final files = FileOpenScope.find(context)!;
                return Column(
                  children: [
                    TextButton(
                      onPressed: () => files.openLink(FileLink(log.path)),
                      child: const Text('Read log'),
                    ),
                    TextButton(
                      onPressed: () =>
                          files.openLink(const FileLink('app.apk')),
                      child: const Text('Get APK'),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );

    final preview = find.byType(TextPreview);
    await tester.tap(find.text('Read log'));
    await waitForAsync(tester, () => preview.evaluate().isNotEmpty);
    expect(find.text('Built outside the project'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Get APK'));
    final download = find.text('Download');
    await waitForAsync(tester, () => download.evaluate().isNotEmpty);
    expect(
      find.text('This file type doesn\'t have a preview.'),
      findsOneWidget,
    );
    await tester.tap(download);
    final saved = p.join(downloads, 'app.apk');
    final done = find.text('Downloaded to $saved');
    await waitForAsync(tester, () => done.evaluate().isNotEmpty);
    expect(File(saved).readAsBytesSync(), apk);
    expect(File('$saved.download').existsSync(), isFalse);
    await tester.tap(find.text('Open in Default App'));
    await tester.pumpAndSettle();
    expect(opened, [saved]);

    // Downloaded again: kept beside the first.
    await tester.tap(find.text('Get APK'));
    await waitForAsync(tester, () => download.evaluate().isNotEmpty);
    await tester.tap(download);
    final again = p.join(downloads, 'app (2).apk');
    await waitForAsync(
      tester,
      () => find.text('Downloaded to $again').evaluate().isNotEmpty,
    );
    expect(File(again).readAsBytesSync(), apk);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('the Windows header toggles the linked conversation side panel', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('bao-link-panel-');
    addTearDown(() => root.deleteSync(recursive: true));
    await setUpLinks(
      disposeClientWorkspace: false,
      projects: [Project('Fixture', root.path)],
    );
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();

    final toggle = find.descendant(
      of: find.byType(WindowHeader),
      matching: find.byType(SidePanelToggle),
    );
    final panel = find.byType(LinkedSidePanelView);
    final rail = find.byKey(const ValueKey('side-panel-rail'));
    expect(rail, findsNothing);
    expect(toggle, findsNothing);
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await tester.pumpAndSettle();
    expect(toggle, findsOneWidget);
    expect(tester.widget<SidePanelToggle>(toggle).shown, isFalse);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(panel, findsOneWidget);
    expect(tester.widget<SidePanelToggle>(toggle).shown, isTrue);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(panel, findsNothing);
    expect(tester.widget<SidePanelToggle>(toggle).shown, isFalse);
    expect(rail, findsOneWidget);
    for (final section in alwaysShownSections) {
      final button = find.descendant(
        of: rail,
        matching: find.byWidgetPredicate(
          (w) => w is SidebarIconButton && w.command == section.command,
        ),
      );
      await tester.tap(button);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(rail, findsNothing);
      final view = tester.widget<LinkedSidePanelView>(panel);
      expect(view.panel.tabsOf(view.conversation).shown, section);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(rail, findsOneWidget);
    }
    tester.view.physicalSize = const Size(480, 900);
    await tester.pumpAndSettle();
    expect(rail, findsNothing);
    expect(toggle, findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    final view = tester.widget<LinkedSidePanelView>(panel);
    expect(view.panel.tabsOf(view.conversation).shown, SidePanelSection.terminal);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('browses the host project read-only in the side panel', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final root = Directory.systemTemp.createTempSync('bao-link-browse-');
    addTearDown(() => root.deleteSync(recursive: true));
    final hostRoot = Directory('${root.path}/host')..createSync();
    Directory('${hostRoot.path}/lib').createSync();
    File('${hostRoot.path}/lib/main.dart').writeAsStringSync('void main() {}');
    File('${hostRoot.path}/notes.txt').writeAsStringSync('Hosted notes');
    const apk = [0x50, 0x4b, 0x03, 0x04, 0, 1, 2, 3];
    File('${hostRoot.path}/app.apk').writeAsBytesSync(apk);

    await setUpLinks(projects: [Project('Fixture', hostRoot.path)]);
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    await tester.pumpAndSettle();
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await tester.pumpAndSettle();

    final link = client.desktops;
    expect(link.supportsProjectFiles, isTrue);
    final project = link.state!.projects.single;
    expect(link.projectOf(link.session!)?.id, project.id);
    final files = link.projectFilesOf(project)!;
    expect(link.projectFilesOf(project), same(files));
    final rootPath = project.path;
    String at(String relative) => p.join(rootPath, relative);

    /// [future]'s outcome, the host answering meanwhile.
    Future<T> settled<T>(Future<T> future) async {
      var done = false;
      late T value;
      Object? error;
      unawaited(
        future.then(
          (result) {
            value = result;
            done = true;
          },
          onError: (Object failure) {
            error = failure;
            done = true;
          },
        ),
      );
      await waitForAsync(tester, () => done);
      if (error case final error?) throw error;
      return value;
    }

    final listed = await settled(files.list(rootPath));
    expect(
      {for (final file in listed) file.name: file.isDirectory},
      {'lib': true, 'notes.txt': false, 'app.apk': false},
    );
    expect(
      [for (final file in await settled(files.list(at('lib')))) file.path],
      [at('lib/main.dart')],
    );
    expect(await settled(files.read(at('lib/main.dart'))), 'void main() {}');
    await expectLater(
      settled(files.read(at('app.apk'))),
      throwsA(isA<IdeBinaryFileException>()),
    );
    expect(await settled(files.readBytes(at('app.apk'))), apk);
    expect((await settled(files.listProject(rootPath))).paths.toSet(), {
      at('lib/main.dart'),
      at('notes.txt'),
      at('app.apk'),
    });
    await expectLater(
      settled(files.read(at('missing.txt'))),
      throwsA(isA<IdeFileNotFoundException>()),
    );
    await expectLater(
      settled(files.write(at('notes.txt'), 'changed')),
      throwsA(isA<IdeFileAccessDeniedException>()),
    );
    expect(
      File('${hostRoot.path}/notes.txt').readAsStringSync(),
      'Hosted notes',
    );

    final panel = AgentSidePanel();
    addTearDown(panel.dispose);
    final conversation = Object();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Material(
          child: AgentSidePanelArea(
            panel: panel,
            // A files-only host advertises no session tools.
            rail: LinkedSidePanelRail(
              session: link.session!,
              tools: null,
              onSelect: (section) => panel.showSection(conversation, section),
            ),
            builder: (context) => LinkedSidePanelView(
              panel: panel,
              conversation: conversation,
              files: files,
              root: rootPath,
              paths: files.paths,
              title: project.name,
              explorerKey: 'link:test',
            ),
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    final buttons = find.descendant(
      of: find.byType(LinkedSidePanelRail),
      matching: find.byType(SidebarIconButton),
    );
    expect(buttons, findsOneWidget);
    await tester.tap(buttons);
    Finder row(String name) => find.descendant(
      of: find.byType(IdeExplorer),
      matching: find.text(name),
    );
    await waitForAsync(tester, () => row('notes.txt').evaluate().isNotEmpty);
    expect(row('lib'), findsOneWidget);
    expect(row('app.apk'), findsOneWidget);
    expect(find.byKey(const ValueKey(SidePanelSection.changes)), findsNothing);
    expect(find.byKey(const ValueKey(SidePanelSection.terminal)), findsNothing);
    expect(find.byKey(const ValueKey(SidePanelSection.usage)), findsNothing);

    await tester.tap(row('notes.txt'));
    final text = find.textContaining('Hosted notes', findRichText: true);
    await waitForAsync(tester, () => text.evaluate().isNotEmpty);

    // Only looked at: nothing made, renamed or deleted there.
    await tester.tapAt(
      tester.getCenter(row('notes.txt')),
      buttons: kSecondaryMouseButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(find.text('Copy Path'), findsOneWidget);
    expect(find.text('New File...'), findsNothing);
    expect(find.text('Rename...'), findsNothing);
    expect(find.text('Delete'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // A file the conversation names opens there too, read-only.
    panel.open(
      conversation,
      FileOpenRequest(at('lib/main.dart'), readOnly: true),
      listAway: true,
    );
    final code = find.textContaining('void main()', findRichText: true);
    await waitForAsync(tester, () => code.evaluate().isNotEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'the linked usage rail reads only the followed session statistics',
    (tester) async {
      tester.view.physicalSize = const Size(1500, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final original = UsageLedger.current;
      final ledger = UsageLedger.current = UsageLedger(MemoryUsageStorage());
      addTearDown(() {
        UsageLedger.current = original;
        ledger.dispose();
      });
      await openLinkedDesktop(
        tester,
        beforePairing: () {
          kernel.sessionId = 'host-usage';
          for (final id in ['host-usage', 'another-session']) {
            ledger.record(
              UsageCall(
                session: id,
                at: DateTime.now(),
                duration: const Duration(seconds: 2),
                status: 200,
                provider: 'fixture',
                model: 'host-model',
                input: 1234,
                output: 56,
                account: 'private',
                traceId: 'private',
                project: 'private',
              ),
            );
          }
        },
      );
      final rail = find.byType(LinkedSidePanelRail);
      await tester.tap(
        find.descendant(
          of: rail,
          matching: find.byWidgetPredicate(
            (w) =>
                w is SidebarIconButton &&
                w.command == SidePanelSection.usage.command,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ConversationUsageView), findsOneWidget);
      final overview = tester.widget<UsageOverview>(find.byType(UsageOverview));
      final call = overview.summary.calls.single;
      expect(call.input, 1234);
      expect(call.output, 56);
      expect(call.account, isNull);
      expect(call.traceId, isNull);
      expect(call.project, isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      client.desktops.selectHost(null);
      unawaited(host.setDesktopEnabled(false));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('shows read-only Git diffs and live command logs on a link', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1600, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final temp = Directory.systemTemp.createTempSync('bao-link-tools-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final root = Directory(p.join(temp.path, 'project'))..createSync();
    final file = File(p.join(root.path, 'example.txt'))
      ..writeAsStringSync('before\n');
    void git(List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: root.path);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    }

    git(['init', '-q']);
    git(['config', 'core.autocrlf', 'false']);
    git(['add', 'example.txt']);
    git([
      '-c',
      'user.name=Fixture',
      '-c',
      'user.email=fixture@example.invalid',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '-qm',
      'Initial',
    ]);
    file.writeAsStringSync('staged\n');
    git(['add', 'example.txt']);
    file.writeAsStringSync('working\n');
    File(p.join(root.path, 'new.txt')).writeAsStringSync('untracked\n');
    final log = File(p.join(temp.path, 'test.output'))
      ..writeAsStringSync('Started on host\n');

    await setUpLinks(projects: [Project('Fixture', root.path)]);
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final link = client.desktops;
    link.openSession(WorkspaceBridge.idOf(thread));
    final task = KernelTask(
      id: 'build',
      description: 'Run fixture tests',
      kind: KernelTaskKind.command,
      status: CommandStatus.running,
      startedAt: DateTime.now(),
      outputFile: log.path,
    );
    void report(KernelTask state) => kernel._events.add(
      TasksReported(++kernel._seq, [
        state,
        KernelTask(
          id: 'other',
          description: 'Subagent fixture',
          kind: KernelTaskKind.agent,
          status: CommandStatus.running,
          startedAt: task.startedAt,
        ),
      ]),
    );
    report(task);
    await tester.pumpAndSettle();
    await waitForAsync(
      tester,
      () => link.session?.commandTasks.isNotEmpty == true,
    );

    final remote = link.session!;
    final files = link.projectFilesOf(link.projectOf(remote)!)!;
    final tools = link.toolsOf(remote)!;
    expect(tools.gitChanges, isTrue);
    expect(tools.taskOutput, isTrue);
    final panel = AgentSidePanel();
    addTearDown(panel.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Material(
          child: AgentSidePanelArea(
            panel: panel,
            rail: LinkedSidePanelRail(
              session: remote,
              tools: tools,
              onSelect: (section) => panel.showSection(remote, section),
            ),
            builder: (context) => LinkedSidePanelView(
              panel: panel,
              conversation: remote,
              session: remote,
              tools: tools,
              files: files,
              root: root.path,
              paths: files.paths,
              title: 'Fixture',
              explorerKey: 'link:tools-fixture',
            ),
            child: const SizedBox.expand(),
          ),
        ),
      ),
    );
    final gitBadge = find.byKey(
      const ValueKey(('rail', SidePanelSection.changes)),
    );
    final commandBadge = find.byKey(
      const ValueKey(('rail', SidePanelSection.terminal)),
    );
    await waitForAsync(tester, () => gitBadge.evaluate().isNotEmpty);
    expect(
      find.descendant(of: gitBadge, matching: find.text('3')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: commandBadge, matching: find.text('1')),
      findsOneWidget,
    );
    panel.show();
    await tester.pump();
    Finder section(SidePanelSection value) => find.byKey(ValueKey(value));
    await tester.tap(section(SidePanelSection.changes));
    await waitForAsync(
      tester,
      () => find.text('new.txt').evaluate().isNotEmpty,
    );
    expect(find.text('Staged Changes'), findsOneWidget);
    expect(find.text('Untracked Files'), findsOneWidget);
    expect(find.text('example.txt'), findsNWidgets(2));
    await tester.tap(find.text('example.txt').first);
    final diff = find.byType(IdeCodeDiff);
    await waitForAsync(tester, () => diff.evaluate().isNotEmpty);
    final shown = tester.widget<IdeCodeDiff>(diff);
    expect(shown.original, 'before\n');
    expect(shown.modified, 'staged\n');
    expect(shown.onEdit, isNull);
    expect(file.readAsStringSync(), 'working\n');

    await tester.tap(section(SidePanelSection.terminal));
    Finder output(String text) => find.textContaining(text, findRichText: true);
    await waitForAsync(
      tester,
      () => output('Started on host').evaluate().isNotEmpty,
    );
    expect(find.text('Subagent fixture'), findsNothing);
    expect(
      tester
          .widgetList<EditableText>(find.byType(EditableText))
          .every((e) => e.readOnly),
      isTrue,
    );
    log.writeAsStringSync('Tests running\n', mode: FileMode.append);
    await tester.pump(const Duration(seconds: 1));
    await waitForAsync(
      tester,
      () => output('Tests running').evaluate().isNotEmpty,
    );
    log.writeAsStringSync('All passed\n', mode: FileMode.append);
    report(task.copyWith(status: CommandStatus.succeeded));
    await waitForAsync(
      tester,
      () => output('All passed').evaluate().isNotEmpty,
    );
    expect(find.text('Completed'), findsOneWidget);
    panel.hide();
    await tester.pump();
    expect(commandBadge, findsNothing);
    await waitForAsync(tester, () => gitBadge.evaluate().isNotEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    link.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('shows and refreshes quota on the host for the selected model', (
    tester,
  ) async {
    final quota = _FixtureQuota();
    addTearDown(quota.dispose);
    await setUpLinks(disposeClientWorkspace: false, quota: quota);
    await tester.pump();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(thread.title));
    await tester.pumpAndSettle();

    final pill = find.text('5h 75% left');
    expect(pill, findsOneWidget);
    expect(quota.requests, [(model: 'lite', forced: false)]);
    await tester.tap(pill);
    await tester.pumpAndSettle();
    expect(find.text('Studio Models'), findsOneWidget);
    expect(find.text('workspace@example.test'), findsOneWidget);
    expect(find.text('75% left'), findsOneWidget);
    await tester.tap(find.byTooltip('Refresh Quota Data'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(quota.requests.last, (model: 'lite', forced: true));
    expect(find.text('5h 55% left'), findsOneWidget);
    expect(find.text('55% left'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    await pick(tester, 'Fixture Lite', 'Fixture Pro');
    expect(quota.requests.last, (model: 'pro', forced: false));
    expect(find.text('5h 55% left'), findsNothing);
    expect(find.byTooltip('Refresh Quota Data'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets('a linked desktop shows the host’s Qoder Credits and factors', (
    tester,
  ) async {
    const models = [ProviderModel(id: 'flash')];
    final providers = ModelProviders.memory(
      providers: const [
        ModelProvider(
          id: 'q',
          name: 'Qoder',
          protocol: ProviderProtocol.qoder,
          models: models,
        ),
        ModelProvider(
          id: 'cn',
          name: 'Qoder CN',
          protocol: ProviderProtocol.qoderCn,
          models: models,
        ),
        ModelProvider(id: 'gateway', name: 'Gateway', models: models),
      ],
    );
    final codex = CodexUnavailable();
    var now = DateTime(2026);
    final queries = <QoderEdition, List<Completer<QoderAccountSnapshot?>>>{};
    final qoder = QoderBalanceService((edition) {
      final next = Completer<QoderAccountSnapshot?>();
      (queries[edition] ??= []).add(next);
      return next.future;
    }, now: () => now);
    addTearDown(providers.dispose);
    addTearDown(codex.dispose);
    addTearDown(qoder.dispose);
    await setUpLinks(
      disposeClientWorkspace: false,
      quota: LinkQuota(providers: providers, codex: codex, qoder: qoder),
    );
    kernel.model.options.addAll([
      for (final (id, label) in [
        ('q', 'Qoder Flash'),
        ('cn', 'CN Flash'),
        ('gateway', 'Gateway Flash'),
      ])
        KernelOption(modelRef(id, 'flash'), label, Icons.bolt, ''),
    ]);
    await tester.pump();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(thread.title));
    await tester.pumpAndSettle();
    expect(queries, isEmpty);

    // The menu requests the host's catalog even before Qoder is selected.
    await tester.tap(find.text('Fixture Lite'));
    await tester.pumpAndSettle();
    expect(queries.keys, unorderedEquals(QoderEdition.values));
    expect(find.text('0.5×'), findsNothing);
    final global = queries[QoderEdition.global]!;
    final cn = queries[QoderEdition.cn]!;
    global.single.complete(
      const QoderAccountSnapshot(
        balance: QoderBalance(plan: 7.5, addOn: 0, organization: 30),
        modelFactors: {'flash': 0.5},
      ),
    );
    cn.single.complete(
      const QoderAccountSnapshot(
        balance: QoderBalance(plan: 99),
        modelFactors: {'flash': 0},
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.text('0.5×'), findsOneWidget);
    expect(find.text('0×'), findsOneWidget);
    final options = client.desktops.session!.choice('model')!.options;
    expect(
      {for (final option in options) option.label: option.qoderFactor},
      {
        'Fixture Lite': null,
        'Fixture Pro': null,
        'Qoder Flash': 0.5,
        'CN Flash': 0,
        'Gateway Flash': null,
      },
    );
    await tester.tap(find.text('Qoder Flash'));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    final pill = find.text(
      'Qoder · Plan: 7.5 Credits left · Chat rounds unavailable',
    );
    expect(pill, findsOneWidget);
    expect(global, hasLength(1));
    await tester.tap(pill);
    await tester.pumpAndSettle();
    expect(find.text('Add-on: 0 Credits left'), findsOneWidget);
    expect(
      find.text('Shared organization quota: 30 Credits left'),
      findsOneWidget,
    );

    await tester.tap(find.byTooltip('Refresh Quota Data'));
    await tester.pump();
    expect(global, hasLength(2));
    expect(cn, hasLength(1));
    global.last.complete(
      const QoderAccountSnapshot(balance: QoderBalance(plan: 4.5)),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(find.textContaining('Plan: 4.5 Credits left'), findsWidgets);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // The host refreshes when a turn ends even without a local chat view.
    now = now.add(const Duration(seconds: 31));
    kernel.qoderRounds[QoderEdition.global] = 1;
    kernel.reportReply('Finished on the host');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(global, hasLength(3));
    global.last.complete(
      const QoderAccountSnapshot(balance: QoderBalance(plan: 2)),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(
      find.text('Qoder · Plan: 2 Credits left · This chat: 1 round'),
      findsOneWidget,
    );
    expect(kernel.sent, hasLength(1));

    await pick(tester, 'Qoder Flash', 'CN Flash');
    expect(
      find.text('Qoder CN · Plan: 99 Credits left · Chat rounds unavailable'),
      findsOneWidget,
    );
    expect(find.textContaining('Plan: 2 Credits left'), findsNothing);
    await pick(tester, 'CN Flash', 'Fixture Lite');
    expect(find.textContaining('Credits left'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  test('a linked desktop can use its own reply suggestion setting', () async {
    await setUpLinks();
    final previous = PromptSuggestions.current;
    addTearDown(() => PromptSuggestions.current = previous);
    PromptSuggestions.current = () => false;
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    await pumpEventQueue();
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await pumpEventQueue();

    final session = client.desktops.session!;
    await client.desktops.send(
      session,
      'Show suggestions',
      'on',
      suggestReplies: true,
    );
    expect(kernel.sent.last.notes, contains(ReplySuggestions.on));
    await pumpEventQueue();
    await client.desktops.answer(
      session,
      'approval',
      const ApprovalAnswer(ApprovalDecision.allowOnce),
    );
    await pumpEventQueue();

    PromptSuggestions.current = () => true;
    await client.desktops.send(
      session,
      'Hide suggestions',
      'off',
      suggestReplies: false,
    );
    expect(kernel.sent.last.notes, contains(ReplySuggestions.off));
  });

  testWidgets(
    'starts a chat in a selected project on the linked computer',
    (tester) async {
      const emptyProject = Project('Empty project', '/other');
      await setUpLinks(
        disposeClientWorkspace: false,
        projects: const [Project('BaoCode', '/project'), emptyProject],
      );
      await tester.pump();
      final offer = (await host.beginDesktopPairing())!;
      final pairing = await client.desktops.beginPairing(offer.uri);
      host.approveDesktopPairing();
      await client.desktops.confirmPairing(pairing);
      final locale = AppLocale();
      addTearDown(locale.dispose);
      await tester.pumpWidget(
        BaoCodeApp(
          workspace: clientWorkspace,
          settings: AppSettings(locale: locale, link: client),
        ),
      );
      await tester.pumpAndSettle();

      Finder row(String title) =>
          find.descendant(of: find.byType(Sidebar), matching: find.text(title));

      expect(row(emptyProject.name), findsOneWidget);
      await tester.tap(row('New Chat'));
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining(emptyProject.path));
      await tester.pumpAndSettle();

      final draft = client.desktops.session!;
      expect(draft.ready, isTrue);
      expect(draft.itemCount, 0);
      expect(draft.draftProject, emptyProject.path);
      expect(
        client.desktops.state!.sessions.map((s) => s.id),
        isNot(contains(draft.id)),
      );
      expect(workspace.current, isNull);
      expect(find.text('New chat in Empty project'), findsOneWidget);
      final composer = _linkedComposer('Write the first message…');
      await tester.tap(find.text('Effort · Low'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('High'));
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(find.text('Effort · High'), findsOneWidget);
      await pick(tester, 'Agent', 'Plan');
      expect(kernel.mode.selected, 'plan');
      expect(find.text('Plan'), findsOneWidget);
      await _enterDraft(tester, composer, 'First chat on Studio');
      await tester.pump();
      await tester.tap(find.byTooltip('Send message (Enter)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();

      expect(kernel.sent.single.text, 'First chat on Studio');
      expect(kernel.sentChoices.single, (
        model: 'lite',
        effort: 'high',
        mode: 'plan',
        permission: 'default',
      ));
      expect(workspace.threads.last.project, emptyProject);
      expect(draft.draftProject, isNull);
      expect(row('First chat on Studio'), findsOneWidget);
      expect(clientWorkspace.threads, isEmpty);

      final modifier = defaultTargetPlatform == TargetPlatform.macOS
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(modifier);
      await tester.pumpAndSettle();
      expect(find.textContaining('/project'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(row('BaoCode')));
      addTearDown(mouse.removePointer);
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('New chat in BaoCode'));
      await tester.pumpAndSettle();
      expect(client.desktops.session?.draftProject, '/project');
      expect(client.desktops.session?.ready, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      client.desktops.selectHost(null);
      unawaited(host.setDesktopEnabled(false));
      await tester.pumpAndSettle();
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.linux,
      TargetPlatform.macOS,
    }),
  );

  testWidgets('shows recent sessions with per-project expansion and search', (
    tester,
  ) async {
    await setUpLinks(disposeClientWorkspace: false);
    await tester.pump();
    final project = workspace.projects.single;
    final now = DateTime.now();
    for (var i = 1; i <= 40; i++) {
      final session = workspace.startAgent(project);
      workspace.rename(session, 'Hosted session $i');
      session.updatedAt = now.subtract(Duration(days: i));
    }

    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();

    Finder row(String title) =>
        find.descendant(of: find.byType(Sidebar), matching: find.text(title));

    expect(row('Hosted session 4'), findsOneWidget);
    expect(row('Hosted session 5'), findsNothing);
    expect(row('Hosted session 7'), findsNothing);
    final more = row('Show more (36)').hitTestable();
    final less = row('Show less').hitTestable();
    final togglePosition = tester.getTopLeft(more);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(row('Hosted session 40').hitTestable(), findsNothing);
    expect(tester.getTopLeft(less), togglePosition);
    expect(row('Hosted session 7'), findsOneWidget);
    await tester.tap(row('Hosted session 7'));
    await tester.pumpAndSettle();
    await tester.tap(less);
    await tester.pumpAndSettle();
    expect(row('Hosted session 7'), findsOneWidget);
    expect(row('Hosted session 5'), findsNothing);
    expect(row('Show more (35)'), findsOneWidget);

    await tester.tap(row(project.name));
    await tester.pumpAndSettle();
    expect(row('Hosted session 7'), findsNothing);
    await tester.tap(row('Search'));
    await tester.pump();
    await tester.enterText(find.byType(TextField).first, 'session 5');
    await tester.pumpAndSettle();
    expect(row('Hosted session 5'), findsOneWidget);
    expect(row('Hosted session 7'), findsNothing);
    await tester.tap(find.bySemanticsLabel('Close the search'));
    await tester.pumpAndSettle();
    expect(row('Hosted session 5'), findsNothing);
    await tester.tap(row(project.name));
    await tester.pumpAndSettle();
    expect(row('Hosted session 7'), findsOneWidget);
    expect(row('Show more (35)'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  testWidgets(
    'All merges live paired desktops without changing the filter on open',
    (tester) async {
      const localProject = Project('Local project', '/local');
      await setUpLinks(
        disposeClientWorkspace: false,
        clientProjects: const [localProject],
      );
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pump();

      final now = DateTime.now();
      const sharedId = 'same-session-id';
      kernel.sessionId = sharedId;
      workspace.rename(thread, 'Studio chat');
      thread.updatedAt = now.subtract(const Duration(hours: 2));
      final local = clientWorkspace.startAgent(localProject);
      local.session.attach();
      kernel.sessionId = 'local-session';
      clientWorkspace.rename(local, 'Local chat');
      local.updatedAt = now.subtract(const Duration(hours: 1));

      // Same project path and session ID on two different paired computers.
      final otherWorkspace = Workspace(
        projects: [thread.project],
        kernels: [thread.kernel],
      );
      final otherThread = otherWorkspace.startAgent(thread.project);
      otherThread.session.attach();
      kernel.sessionId = sharedId;
      otherThread.session.send(const ComposerMessage(text: 'Only on Office'));
      await tester.pump();
      otherWorkspace.rename(otherThread, 'Office chat');
      otherThread.updatedAt = now;
      final office = LinkHost(
        workspace: otherWorkspace,
        platform: _SharedPlatform(network, 'Office'),
      );
      addTearDown(() {
        office.dispose();
        otherWorkspace.dispose();
      });
      await office.load();
      for (final remote in [host, office]) {
        final offer = (await remote.beginDesktopPairing())!;
        final pairing = await client.desktops.beginPairing(offer.uri);
        remote.approveDesktopPairing();
        await client.desktops.confirmPairing(pairing);
      }

      final locale = AppLocale();
      addTearDown(locale.dispose);
      await tester.pumpWidget(
        BaoCodeApp(
          workspace: clientWorkspace,
          settings: AppSettings(locale: locale, link: client),
        ),
      );
      await tester.pumpAndSettle();
      Finder row(String title, {bool exact = true}) => find.descendant(
        of: find.byType(Sidebar),
        matching: exact ? find.text(title) : find.textContaining(title),
      );
      double top(String title, {bool exact = true}) =>
          tester.getTopLeft(row(title, exact: exact)).dy;

      expect(clientWorkspace.sshHosts, isEmpty);
      expect(row('Office chat'), findsOneWidget);
      expect(row('Studio chat'), findsNothing);
      expect(row('Local chat'), findsNothing);
      await tester.tap(row('Office'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('All').last);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpAndSettle();
      expect(row('All'), findsOneWidget);
      expect(
        top('BaoCode · Office'),
        lessThan(top('Local project · This Computer')),
      );
      expect(
        top('Local project · This Computer'),
        lessThan(top('BaoCode · Studio')),
      );
      expect(row('Studio chat'), findsOneWidget);
      expect(row('Office chat'), findsOneWidget);

      await tester.tap(row('Studio chat'));
      await tester.pumpAndSettle();
      expect(client.desktops.host?.id, host.id);
      expect(client.desktops.session?.id, sharedId);
      expect(client.desktops.session?.ready, isTrue);
      expect(row('All'), findsOneWidget);
      expect(row('Office chat'), findsOneWidget);
      expect(row('Local chat'), findsOneWidget);

      await tester.tap(row('Office chat'));
      await tester.pumpAndSettle();
      expect(client.desktops.host?.id, office.id);
      final selected = client.desktops.session!;
      expect(selected.id, sharedId);
      expect(selected.ready, isTrue);
      expect(
        [for (var i = 0; i < selected.itemCount; i++) selected.itemAt(i)]
            .whereType<UserMessageItem>()
            .map((item) => item.text),
        contains('Only on Office'),
      );
      await tester.tap(row('Local chat'));
      await tester.pumpAndSettle();
      expect(client.desktops.host, isNull);
      expect(clientWorkspace.current, same(local));
      expect(row('All'), findsOneWidget);

      workspace.rename(thread, 'Studio renamed');
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      expect(row('Studio renamed'), findsOneWidget);

      final older = workspace.startAgent(thread.project);
      older.session.attach();
      kernel.sessionId = 'older-on-studio';
      workspace.rename(older, 'Older on Studio');
      older.updatedAt = now.subtract(const Duration(days: 2));
      workspace.reorder(thread.project, [older, thread]);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      expect(top('Older on Studio'), lessThan(top('Studio renamed')));

      workspace.setPinnedProject(thread.project, true);
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      expect(top('BaoCode · Studio'), lessThan(top('BaoCode · Office')));

      await pick(tester, 'By project', 'Date');
      final localTop = top('Local chat', exact: false);
      expect(top('Office chat'), lessThan(localTop));
      expect(localTop, lessThan(top('Studio renamed')));

      // Losing a background connection hides stale rows until it reconnects.
      hostPlatform.node!.connections.last.close();
      await tester.pumpAndSettle();
      expect(row('Studio renamed'), findsNothing);
      expect(row('Office chat'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();
      expect(row('Studio renamed'), findsOneWidget);

      // Revoking one background connection removes only that computer's rows.
      office.forgetDesktopClient(client.id);
      await tester.pumpAndSettle();
      expect(row('Office chat'), findsNothing);
      expect(row('Studio renamed'), findsOneWidget);
      expect(row('Local chat', exact: false), findsOneWidget);
      await pick(tester, 'All', 'This Computer');
      expect(row('Studio renamed'), findsNothing);
      expect(row('Local chat', exact: false), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      unawaited(host.setDesktopEnabled(false));
      unawaited(office.setDesktopEnabled(false));
      await tester.pumpAndSettle();
    },
  );

  test('persists a directional pairing, reconnects the selected session and revokes access', () async {
    await setUpLinks();
    await pumpEventQueue();
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    expect(pairing.code, host.desktopPending!.code);
    host.approveDesktopPairing();
    expect(host.desktopClients, isEmpty);
    await client.desktops.confirmPairing(pairing);
    await pumpEventQueue();
    expect(
      client.desktops.state!.sessions.single.id,
      WorkspaceBridge.idOf(thread),
    );
    expect(host.desktopClients, {client.id: 'Laptop'});
    expect(host.desktopOffer, isNull);
    expect(host.desktops.hosts, isEmpty);
    expect(client.desktopEnabled, isFalse);
    expect(hostPlatform.advertised, isEmpty);

    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await pumpEventQueue();
    final selected = client.desktops.session!;
    expect(selected.ready, isTrue);
    await host.setDesktopEnabled(false);
    await pumpEventQueue();
    expect(client.desktops.connected, isFalse);
    expect(selected.ready, isFalse);
    await host.setDesktopEnabled(true);
    client.desktops.reconnect();
    await pumpEventQueue();
    expect(client.desktops.session, same(selected));
    expect(selected.ready, isTrue);

    expect(
      await client.desktops.createSession(
        client.desktops.state!.projects.single,
      ),
      isTrue,
    );
    await pumpEventQueue();
    final draft = client.desktops.session!;
    expect(draft.id, isNot(selected.id));
    expect(draft.ready, isTrue);
    await host.setDesktopEnabled(false);
    await pumpEventQueue();
    expect(draft.ready, isFalse);
    await host.setDesktopEnabled(true);
    client.desktops.reconnect();
    await pumpEventQueue();
    expect(client.desktops.session, same(draft));
    expect(draft.ready, isTrue);
    expect(
      client.desktops.state!.sessions.map((s) => s.id),
      isNot(contains(draft.id)),
    );

    final reopened = LinkHost(
      workspace: clientWorkspace,
      platform: clientPlatform,
    );
    addTearDown(reopened.dispose);
    await reopened.load();
    expect(reopened.desktops.hosts.single.id, host.id);

    host.forgetDesktopClient(client.id);
    await pumpEventQueue();
    expect(client.desktops.host, isNull);
    expect(client.desktops.hosts, isEmpty);
    expect(host.desktopClients, isEmpty);
  });

  test('a linked desktop stops, edits and manages the hosted conversation', () async {
    await setUpLinks();
    final first = kernel;
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    await pumpEventQueue();
    final links = client.desktops;
    expect(links.supportsSessionActionsOn(host.id), isTrue);
    links.openSession(WorkspaceBridge.idOf(thread));
    await pumpEventQueue();
    final session = links.session!;
    expect(links.supportsControls, isTrue);
    expect(links.supportsChoice('context'), isTrue);
    expect(session.canEditMessages, isTrue);
    final unsupported = throwsA(
      isA<LinkRemoteException>().having(
        (error) => error.code,
        'code',
        LinkErrors.unsupported,
      ),
    );
    final notFound = throwsA(
      isA<LinkRemoteException>().having(
        (error) => error.code,
        'code',
        LinkErrors.notFound,
      ),
    );

    // Files named in the message go with it.
    await links.send(
      session,
      'Look at @lib/main.dart',
      'mention',
      suggestReplies: false,
      mentions: const ['lib/main.dart'],
    );
    await _until(
      () => session.interaction?['id'] == 'approval',
      'approval ${session.interaction} ${session.isStreaming} ${first.sent.length}',
    );
    expect(
      first.sent.last.mentions.any((path) => path.endsWith('lib/main.dart')),
      isTrue,
    );
    expect(session.isStreaming, isTrue);

    // The approval offers no Always: none taken.
    await expectLater(
      links.answer(
        session,
        'approval',
        const ApprovalAnswer(ApprovalDecision.allowAlways),
      ),
      throwsA(isA<LinkRemoteException>()),
    );
    expect(first.decisions, isEmpty);

    // Stopped from here, as on the host.
    await links.stop(session);
    expect(first.cancels, 1);
    await links.answer(
      session,
      'approval',
      const ApprovalAnswer(ApprovalDecision.allowOnce),
    );
    await _until(() => session.interaction == null, 'answered');

    // One that offers it is always allowed.
    first.ask(
      const ApprovalRequest(
        id: 'always',
        title: 'Run the checks?',
        toolName: 'Shell',
        alwaysAllowLabel: 'Yes, and don’t ask again for flutter test',
      ),
    );
    await _until(() => session.interaction?['always'] != null, 'always');
    await links.answer(
      session,
      'always',
      const ApprovalAnswer(ApprovalDecision.allowAlways),
    );
    expect(first.decisions, [
      ApprovalDecision.allowOnce,
      ApprovalDecision.allowAlways,
    ]);
    await _until(() => !session.isStreaming, 'ended');

    // A task not running, no plan put, an agent that cannot go back: told.
    await links.stopTask(session, 'gone');
    await expectLater(links.startPlan(session), notFound);
    expect(session.awaitingPlan, isNull);
    await expectLater(
      links.edit(session, 0, const ComposerMessage(text: 'Edited')),
      unsupported,
    );
    await expectLater(links.rewindPlan(session, 0), unsupported);
    // Asked from the history: nothing to ask, as from a host before it.
    expect(await session.rewindPlanAt(0), isEmpty);
    await links.keepChanges(session);
    await links.undoChanges(session, const ['lib/main.dart']);

    // Renamed, pinned, archived and deleted there.
    final id = WorkspaceBridge.idOf(thread);
    await links.renameSession(host.id, id, 'Renamed from the laptop');
    expect(thread.title, 'Renamed from the laptop');
    await links.pinSession(host.id, id, true);
    expect(thread.pinned, isTrue);
    await links.pinSession(host.id, id, false);
    expect(thread.pinned, isFalse);
    final other = workspace.startAgent(workspace.projects.first);
    other.session.attach();
    other.session.send(const ComposerMessage(text: 'Another conversation'));
    await pumpEventQueue();
    await links.archiveSession(host.id, WorkspaceBridge.idOf(other));
    expect(other.archived, isTrue);
    // Archived, it is no longer the desktop's to reach.
    await expectLater(
      links.deleteSession(host.id, WorkspaceBridge.idOf(other)),
      notFound,
    );
    await links.deleteSession(host.id, id);
    await pumpEventQueue();
    expect(workspace.threads, isNot(contains(thread)));
  });

  testWidgets('stops the hosted turn from the linked composer', (tester) async {
    await setUpLinks(disposeClientWorkspace: false);
    final first = kernel;
    final offer = (await host.beginDesktopPairing())!;
    final pairing = await client.desktops.beginPairing(offer.uri);
    host.approveDesktopPairing();
    await client.desktops.confirmPairing(pairing);
    final locale = AppLocale();
    addTearDown(locale.dispose);
    await tester.pumpWidget(
      BaoCodeApp(
        workspace: clientWorkspace,
        settings: AppSettings(locale: locale, link: client),
      ),
    );
    await tester.pumpAndSettle();
    client.desktops.openSession(WorkspaceBridge.idOf(thread));
    await tester.pumpAndSettle();
    final remote = client.desktops.session!;
    expect(remote.ready, isTrue);
    ComposerSendButton button() =>
        tester.widget<ComposerSendButton>(find.byType(ComposerSendButton));
    expect(button().streaming, isFalse);

    final composer = _linkedComposer();
    await _enterDraft(tester, composer, 'Run the checks');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(remote.isStreaming, isTrue);
    expect(button().streaming, isTrue);
    await tester.tap(find.byType(ComposerSendButton));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(first.cancels, 1);

    await tester.pumpWidget(const SizedBox.shrink());
    client.desktops.selectHost(null);
    unawaited(host.setDesktopEnabled(false));
    await tester.pumpAndSettle();
  });

  test(
    'rejects phone invitations for desktop pairing and limits desktop requests',
    () async {
      await setUpLinks();
      await pumpEventQueue();
      final phoneOffer = (await host.beginPairing())!;
      await host.setDesktopEnabled(true);
      await expectLater(
        client.desktops.beginPairing(phoneOffer.uri),
        throwsA(
          isA<LinkRemoteException>().having(
            (error) => error.code,
            'code',
            LinkErrors.badToken,
          ),
        ),
      );
      expect(host.desktopPending, isNull);
      expect(host.offer, same(phoneOffer));

      final offer = (await host.beginDesktopPairing())!;
      final desktopIdentity = LinkIdentity.generate();
      final node = hostPlatform.phone(desktopIdentity);
      addTearDown(node.close);
      final desktop = await LinkPeer.connect(await node.connect(offer.address));
      addTearDown(desktop.close);
      await desktop.call(LinkMethods.hello, {
        'client': desktopLinkClient,
        'name': 'Desktop',
        'token': encodeKey(offer.token),
      });
      final blocked = throwsA(
        isA<LinkRemoteException>().having(
          (error) => error.code,
          'code',
          LinkErrors.unknown,
        ),
      );
      final session = WorkspaceBridge.idOf(thread);
      await expectLater(
        desktop.call(LinkMethods.choose, {
          'session': session,
          'kind': 'permission',
          'option': 'acceptEdits',
        }),
        throwsA(
          isA<LinkRemoteException>().having(
            (error) => error.code,
            'code',
            LinkErrors.unpaired,
          ),
        ),
      );
      final needsFollow = throwsA(
        isA<LinkRemoteException>().having(
          (error) => error.code,
          'code',
          LinkErrors.notFound,
        ),
      );
      host.approveDesktopPairing();
      await desktop.call(LinkMethods.confirm);
      await expectLater(
        desktop.call(LinkMethods.sessionUsage, {'session': session}),
        needsFollow,
      );
      await expectLater(
        desktop.call(LinkMethods.gitStatus, {'session': session}),
        needsFollow,
      );
      await expectLater(
        desktop.call(LinkMethods.desktopTaskOutput, {
          'session': session,
          'task': 'arbitrary',
        }),
        needsFollow,
      );
      await expectLater(desktop.call(LinkMethods.screenStatus), blocked);
      final unsupported = throwsA(
        isA<LinkRemoteException>().having(
          (error) => error.code,
          'code',
          LinkErrors.unsupported,
        ),
      );
      // A context size goes with the model it is for, as an effort does.
      await expectLater(
        desktop.call(LinkMethods.choose, {
          'session': session,
          'kind': 'context',
          'option': 'anything',
        }),
        unsupported,
      );
      await expectLater(
        desktop.call(LinkMethods.choose, {
          'session': session,
          'kind': 'fast',
          'option': 'on',
        }),
        blocked,
      );
      await expectLater(
        desktop.call(LinkMethods.choose, {
          'session': session,
          'kind': 'permission',
          'option': 'anything',
        }),
        unsupported,
      );
      expect(kernel.permission.selected, 'default');
      await expectLater(
        desktop.call(LinkMethods.choose, {
          'session': session,
          'kind': 'model',
          'option': 'unavailable',
        }),
        unsupported,
      );
      await expectLater(
        desktop.call(LinkMethods.choose, {
          'session': session,
          'kind': 'effort',
          'model': 'pro',
          'option': 'high',
        }),
        unsupported,
      );
      expect(kernel.effort.selected, 'low');
      // A project's files are browsed as the phone does (the side panel),
      // but nothing is put on the host, nor a bot's folder read.
      expect(
        await desktop.call(LinkMethods.files, {'project': '/project'}),
        isA<Map<String, Object?>>(),
      );
      await expectLater(
        desktop.call(LinkMethods.upload, {
          'project': '/project',
          'name': 'a.txt',
          'data': 'YQ==',
        }),
        blocked,
      );
      await expectLater(
        desktop.call(LinkMethods.files, {'bot': 'assistant'}),
        throwsA(
          isA<LinkRemoteException>().having(
            (error) => error.code,
            'code',
            LinkErrors.notFound,
          ),
        ),
      );
      // Nothing asked: nothing always allowed.
      await expectLater(
        desktop.call(LinkMethods.answer, {
          'session': WorkspaceBridge.idOf(thread),
          'request': 'approval',
          'answer': {'t': 'approval', 'decision': 'allowAlways'},
        }),
        needsFollow,
      );
      // Nor a bot's files, nor one of the phone's own requests.
      await expectLater(
        desktop.call(LinkMethods.uploadPieces, {
          'bot': 'assistant',
          'name': 'a.txt',
        }),
        throwsA(isA<LinkRemoteException>()),
      );
      await expectLater(desktop.call(LinkMethods.extensions), blocked);
      await expectLater(
        desktop.call(LinkMethods.send, {
          'project': '/project',
          'text': 'Create a new chat',
        }),
        throwsA(isA<LinkRemoteException>()),
      );
      expect(workspace.threads, [thread]);
      expect(host.phones, isEmpty);

      final notFound = throwsA(
        isA<LinkRemoteException>().having(
          (error) => error.code,
          'code',
          LinkErrors.notFound,
        ),
      );
      const question = QuestionRequest(
        id: 'question',
        title: 'Choose a layout',
        questions: [Question(prompt: 'Which layout?', options: [])],
      );
      kernel.ask(question);
      await pumpEventQueue();
      final badAnswer = throwsA(
        isA<LinkRemoteException>().having((error) => error.code, 'code', 'bad'),
      );
      Future<Object?> answer(String request, Map<String, Object?> payload) =>
          desktop.call(LinkMethods.answer, {
            'session': session,
            'request': request,
            'answer': payload,
          });
      await expectLater(
        answer('old-question', {'t': 'question', 'skipped': true}),
        notFound,
      );
      await expectLater(
        answer(question.id, {'t': 'approval', 'decision': 'allowOnce'}),
        badAnswer,
      );
      await expectLater(
        answer(question.id, {
          't': 'question',
          'picks': [true],
        }),
        badAnswer,
      );
      await expectLater(
        answer(question.id, {'t': 'question', 'picks': []}),
        badAnswer,
      );
      expect(thread.session.pendingInteraction, same(question));
      expect(kernel.questionAnswers, isEmpty);
      expect(kernel.decisions, isEmpty);

      await expectLater(
        desktop.call(LinkMethods.draft, {'project': '/unshared'}),
        notFound,
      );
      final unlisted = workspace.startAgent(workspace.projects.single);
      await expectLater(
        desktop.call(LinkMethods.open, {
          'session': WorkspaceBridge.idOf(unlisted),
        }),
        notFound,
      );
      await expectLater(
        desktop.call(LinkMethods.choose, {
          'session': WorkspaceBridge.idOf(unlisted),
          'kind': 'mode',
          'option': 'plan',
        }),
        notFound,
      );
    },
  );
}

Future<void> _until(bool Function() done, [String? reason]) async {
  for (var i = 0; i < 200 && !done(); i++) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(done(), isTrue, reason: reason);
}

class _SharedPlatform extends FakeLinkPlatform {
  _SharedPlatform(this._network, this.name);

  final MemoryLinkNetwork _network;
  final String name;

  @override
  MemoryLinkNetwork get network => _network;

  String? Function(String, String?)? readSessionBranch;

  @override
  String? sessionBranchOf(String folder, String? workPath) =>
      readSessionBranch?.call(folder, workPath);

  @override
  Future<DeviceInfo> device() async =>
      DeviceInfo(name: name, kind: 'mac', system: 'macOS');
}

class _FixtureQuota extends LinkQuota {
  _FixtureQuota()
    : super(providers: ModelProviders.memory(), codex: CodexUnavailable());

  final requests = <({String? model, bool forced})>[];
  final _left = ValueNotifier(75);
  @override
  Listenable get changes => _left;

  @override
  Map<String, Object?>? of(ChatSession session, {bool includeQoder = false}) =>
      session.selected(KernelChoiceKind.model) == 'lite'
      ? {
          'provider': 'Studio Models',
          'accounts': [
            {
              'name': 'workspace@example.test',
              'current': true,
              'windows': [
                {'minutes': 300, 'left': _left.value},
              ],
            },
          ],
        }
      : null;

  @override
  Future<void> refresh(
    ChatSession session, {
    bool force = true,
    bool includeQoder = false,
  }) async {
    requests.add((
      model: session.selected(KernelChoiceKind.model),
      forced: force,
    ));
    if (force) _left.value = 55;
  }

  void dispose() {
    _left.dispose();
    codex.dispose();
    providers.dispose();
  }
}

class _ImageApprovalKernel extends _ApprovalKernel implements AcceptsImages {
  _ImageApprovalKernel(super.descriptor);
}

class _ApprovalKernel
    implements
        AgentKernel,
        SelectsModel,
        SelectsEffort,
        SelectsMode,
        SelectsPermission,
        ReportsContext,
        ReportsQoderRounds,
        ProvidesCommands {
  _ApprovalKernel(this.descriptor);

  @override
  final KernelDescriptor descriptor;

  List<KernelCommand> _commands = const [
    KernelCommand(
      'flash-delegate',
      'Delegate this task to a faster model',
      Icons.auto_awesome_outlined,
      argumentHint: '[task]',
    ),
    KernelCommand(
      'review',
      'Review the changes',
      Icons.rate_review_outlined,
    ),
  ];

  @override
  List<KernelCommand> get commands => _commands;

  void setCommands(List<KernelCommand> commands) {
    _commands = List.unmodifiable(commands);
    _infoChanged();
  }

  final sent = <KernelTurn>[];
  final sentChoices =
      <({String? model, String? effort, String? mode, String? permission})>[];
  final decisions = <ApprovalDecision>[];
  final questionAnswers = <QuestionAnswer>[];
  final _events = StreamController<KernelEvent>.broadcast();
  int _seq = 0;

  @override
  late final model = LocalChoice([
    const KernelOption('lite', 'Fixture Lite', Icons.bolt, ''),
    const KernelOption('pro', 'Fixture Pro', Icons.bolt, ''),
  ], onChanged: (_) => _infoChanged());

  final qoderRounds = <QoderEdition, int>{};

  @override
  int? qoderRoundCount(QoderEdition edition) => qoderRounds[edition];

  @override
  late final effort = _FixtureEffort(this);

  @override
  late final mode = LocalChoice(const [
    KernelOption('agent', 'Agent', Icons.all_inclusive, ''),
    KernelOption('ask', 'Ask', Icons.chat_bubble_outline, ''),
    KernelOption('plan', 'Plan', Icons.checklist, ''),
  ], onChanged: (_) => _infoChanged());

  final _readOnlyPermission = LocalChoice(const []);
  late final _permission = LocalChoice(const [
    KernelOption('default', 'Ask for approval', Icons.shield_outlined, ''),
    KernelOption('acceptEdits', 'Accept edits', Icons.edit_note, ''),
  ], onChanged: (_) => _infoChanged());

  @override
  KernelChoiceSource get permission =>
      mode.selected == 'ask' ? _readOnlyPermission : _permission;

  void _infoChanged() => _events.add(KernelInfoChanged(++_seq));

  void ask(InteractionRequest request) =>
      _events.add(InteractionRequested(++_seq, request));

  @override
  Stream<KernelEvent> get events => _events.stream;

  @override
  KernelHealth get health => const KernelHealth(KernelHealthStatus.ready);

  @override
  String? sessionId;

  @override
  int contextWindow = 0;

  void reportReply(String text) {
    final turn = 'fixture-reply-${_seq + 1}';
    _events.add(TurnStarted(++_seq, turn));
    _events.add(ItemUpserted(++_seq, turn, AssistantTextItem(text)));
    _events.add(TurnEnded(++_seq, turn));
  }

  void reportAgent(AgentItem agent) {
    _events.add(ItemUpserted(++_seq, 'agent-card', agent));
  }

  void reportGoal(KernelGoal? goal) => _events.add(GoalReported(++_seq, goal));

  void reportWorkPath(String path) {
    final turn = 'fixture-work-${_seq + 1}';
    _events.add(TurnStarted(++_seq, turn));
    _events.add(
      ItemUpserted(
        ++_seq,
        turn,
        TerminalItem(command: 'cd "$path"', output: ''),
      ),
    );
    _events.add(TurnEnded(++_seq, turn));
  }

  void reportContext(ContextUsage usage) {
    contextWindow = usage.window;
    _events.add(UsageReported(++_seq, usage));
  }

  @override
  void send(KernelTurn turn) {
    sent.add(turn);
    sentChoices.add((
      model: model.selected,
      effort: effort.selected,
      mode: mode.selected,
      permission: permission.selected,
    ));
    _events.add(TurnStarted(++_seq, turn.id));
    _events.add(
      ItemUpserted(
        ++_seq,
        turn.id,
        UserMessageItem(text: turn.text, images: turn.images),
      ),
    );
    if (sent.length == 1) {
      _events.add(
        ItemUpserted(
          ++_seq,
          'history',
          AssistantTextItem(
            ReplySuggestions.write('Already worked here.', const [
              'Review the changes',
              'Run the checks',
            ]),
          ),
        ),
      );
      _events.add(TurnEnded(++_seq, turn.id));
      return;
    }
    _events.add(
      InteractionRequested(
        ++_seq,
        const ApprovalRequest(
          id: 'approval',
          title: 'Run the link tests?',
          toolName: 'Shell',
          preview: CommandPreview('flutter test test/link/'),
        ),
      ),
    );
  }

  @override
  void answer(String requestId, InteractionAnswer answer) {
    switch (answer) {
      case ApprovalAnswer(:final decision):
        decisions.add(decision);
      case QuestionAnswer():
        questionAnswers.add(answer);
    }
    _events.add(InteractionResolved(++_seq, requestId));
    if (sent.last.notes.any(
      (note) => note == ReplySuggestions.on || note == ReplySuggestions.stillOn,
    )) {
      _events.add(
        ItemUpserted(
          ++_seq,
          'reply:${sent.last.id}',
          AssistantTextItem(
            ReplySuggestions.write('Finished checking.', const [
              'Inspect the result',
            ]),
          ),
        ),
      );
    }
    _events.add(TurnEnded(++_seq, sent.last.id));
  }

  int cancels = 0;

  @override
  void cancel() => cancels++;

  @override
  void restart() {}

  @override
  void prepare() {}

  @override
  void release() {}

  @override
  void dispose() => unawaited(_events.close());

  @override
  Future<void> get stopped => Future.value();
}

class _FixtureEffort implements ModelSetting {
  _FixtureEffort(this.kernel);

  final _ApprovalKernel kernel;
  final _picked = <String, String>{};

  @override
  bool get toggle => false;

  @override
  List<KernelOption> optionsFor(String model) => [
    if (model == 'lite') const KernelOption('low', 'Low', Icons.speed, ''),
    const KernelOption('high', 'High', Icons.speed, ''),
    if (model == 'pro') const KernelOption('max', 'Max', Icons.speed, ''),
  ];

  @override
  String? get selected => selectedFor(kernel.model.selected!);

  @override
  String? selectedFor(String model) =>
      _picked[model] ?? optionsFor(model).first.id;

  @override
  void select(String model, String id) {
    _picked[model] = id;
    kernel.model.select(model);
    kernel._infoChanged();
  }
}
