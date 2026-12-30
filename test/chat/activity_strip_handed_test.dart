// The conversations handed work, in the strip over the composer: the most
// pressing first, under a line counting them that folds them, one at work
// stopped from its row.

import 'package:baocode/chat/chat_models.dart';
import 'package:baocode/chat/panels/activity_strip.dart';
import 'package:baocode/chat/session_links.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

HandedConversation _one(String title, HandedStatus status) =>
    HandedConversation(id: title, title: title, status: status);

final _several = [
  _one('done', HandedStatus.done),
  _one('stopped', HandedStatus.stopped),
  _one('failed', HandedStatus.failed),
  _one('running 1', HandedStatus.running),
  _one('waiting 1', HandedStatus.waiting),
  _one('running 2', HandedStatus.running),
  _one('waiting 2', HandedStatus.waiting),
];

void main() {
  Future<void> pump(
    WidgetTester tester,
    List<HandedConversation> handed, {
    ValueChanged<HandedConversation>? onOpen,
    ValueChanged<HandedConversation>? onStop,
    Object? stateKey,
    List<FileChange> changes = const [],
    double width = 600,
  }) => tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: SizedBox(
            width: width,
            child: ActivityStrip(
              tasks: const [],
              changes: changes,
              onKeep: () {},
              handed: handed,
              onOpenHanded: onOpen ?? (_) {},
              onStopHanded: onStop ?? (_) {},
              stateKey: stateKey,
            ),
          ),
        ),
      ),
    ),
  );

  testWidgets('those waiting on the user come first, then those at work, '
      'failed, and the rest, as they came', (tester) async {
    await pump(tester, _several);
    // Those past the four rows shown are built a scroll away.
    final titles = <String>[];
    void read() {
      for (final text in tester.widgetList<Text>(find.byType(Text))) {
        final title = text.data!;
        if (_several.any((one) => one.title == title) &&
            !titles.contains(title)) {
          titles.add(title);
        }
      }
    }

    read();
    expect(titles.take(4), [
      'waiting 1',
      'waiting 2',
      'running 1',
      'running 2',
    ]);
    expect(find.text('waiting 1').hitTestable(), findsOneWidget);
    expect(find.text('running 2').hitTestable(), findsOneWidget);
    await tester.drag(find.text('running 1'), const Offset(0, -200));
    await tester.pump();
    read();
    expect(titles.skip(4), ['failed', 'done', 'stopped']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a line over several counts them and folds them, still '
      'offering to answer the first that waits', (tester) async {
    final opened = <String>[];
    await pump(tester, _several, onOpen: (one) => opened.add(one.title));
    expect(find.text('2 waiting on you'), findsOneWidget);
    expect(find.text('2 working'), findsOneWidget);

    await tester.tap(find.text('2 working'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('running 1'), findsNothing);
    expect(find.text('2 waiting on you'), findsOneWidget);
    // That line alone, the strip's padding and its border.
    expect(tester.getSize(find.byType(ActivityStrip)).height, 28 + 6 + 2);
    await tester.tap(find.text('Answer'));
    expect(opened, ['waiting 1']);

    await tester.tap(find.text('2 working'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('running 1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('folded, it stays so for its conversation, not others', (
    tester,
  ) async {
    final (one, other) = (Object(), Object());
    await pump(tester, _several, stateKey: one);
    await tester.tap(find.text('2 working'));
    await tester.pumpWidget(const SizedBox());

    await pump(tester, _several, stateKey: other);
    expect(find.text('running 1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await pump(tester, _several, stateKey: one);
    expect(find.text('running 1'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('only one at work is stopped from its row, which is not '
      'opened by it', (tester) async {
    final (opened, stopped) = (<String>[], <String>[]);
    await pump(
      tester,
      [
        _one('running', HandedStatus.running),
        _one('failed', HandedStatus.failed),
        _one('done', HandedStatus.done),
      ],
      onOpen: (one) => opened.add(one.title),
      onStop: (one) => stopped.add(one.title),
    );
    await tester.tap(find.byIcon(Icons.stop_rounded));
    expect(stopped, ['running']);
    expect(opened, isEmpty);
    await tester.tap(find.text('done'));
    expect(opened, ['done']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('one alone has no line over it, and none are shown once all '
      'are over', (tester) async {
    await pump(tester, [_one('running', HandedStatus.running)]);
    expect(find.text('running'), findsOneWidget);
    expect(find.text('1 working'), findsNothing);

    const changes = [FileChange(path: '/a/b.dart', added: 1, removed: 0)];
    await pump(tester, [
      _one('done', HandedStatus.done),
      _one('stopped', HandedStatus.stopped),
    ], changes: changes);
    expect(find.text('done'), findsNothing);
    expect(find.textContaining('working'), findsNothing);
    expect(tester.getSize(find.byType(ActivityStrip)).height, 28 + 6 + 2);
  });

  testWidgets('narrow, nothing overflows', (tester) async {
    await pump(tester, _several, width: 240);
    await tester.tap(find.textContaining('waiting on'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
