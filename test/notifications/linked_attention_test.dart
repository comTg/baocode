import 'package:bao_link/bao_link.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/link/desktop_link.dart';
import 'package:baocode/notifications/attention_host.dart';
import 'package:baocode/notifications/attention_service.dart';
import 'package:baocode/notifications/attention_settings.dart';
import 'package:baocode/workspace/workspace.dart';

/// What the linked computers' lists are told of, as this computer's agents.
void main() {
  late Workspace workspace;
  late _Link link;
  late _Host host;
  late AttentionService service;
  var settings = const AttentionSettings();
  var focused = true;
  (String, String)? viewing;
  final opened = <(String, String)>[];

  setUp(() {
    settings = const AttentionSettings();
    focused = true;
    viewing = null;
    opened.clear();
    workspace = Workspace(projects: const []);
    link = _Link();
    host = _Host();
  });

  void start(WidgetTester tester) {
    service = AttentionService(
      workspace: workspace,
      host: host,
      settings: () => settings,
      l10n: () => englishLocalizations,
      onOpen: (_) => fail('not one of this computer'),
      link: link,
      shownLinked: (host, session) => viewing == (host, session),
      onOpenLinked: (host, session) => opened.add((host, session)),
      focused: () => focused,
    )..start();
    addTearDown(service.dispose);
    addTearDown(workspace.dispose);
  }

  testWidgets('what was there on arrival is not news', (tester) async {
    link.say('a', [
      _session('ask', LinkSessionStatus.needsInput, excerpt: 'Run it?'),
      _session('done', LinkSessionStatus.idle, unread: true),
      _session('busy', LinkSessionStatus.running),
    ]);
    start(tester);
    await tester.pump();
    expect(host.notifications, isEmpty);
    expect(host.sounds, isEmpty);
    // Waiting and unread count all the same.
    expect(host.badge, 2);
    expect(host.trays.last!.waiting.single.title, 'ask · Studio');
    expect(host.trays.last!.labels['running'], '1 running');
  });

  testWidgets('tells of a question and of a turn done', (tester) async {
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    start(tester);
    link.say('a', [
      _session('one', LinkSessionStatus.needsInput, excerpt: 'Which one?'),
    ]);
    await tester.pump();
    expect(host.notifications.single.title, 'one · Studio');
    expect(host.notifications.single.body, 'Needs your input · Which one?');
    expect(host.attentionRequests, 1);
    expect(host.sounds, hasLength(1));
    expect(host.badge, 1);

    // Said again, the same: not told again.
    link.say('a', [
      _session('one', LinkSessionStatus.needsInput, excerpt: 'Which one?'),
    ]);
    await tester.pump();
    expect(host.notifications, hasLength(1));

    link.say('a', [_session('one', LinkSessionStatus.running)]);
    link.say('a', [
      _session(
        'one',
        LinkSessionStatus.idle,
        unread: true,
        excerpt: 'All done.',
      ),
    ]);
    await tester.pump();
    expect(host.notifications.last.body, 'Finished · All done.');
    // The same notification's place, taken by the newer one.
    expect(host.notifications.last.id, host.notifications.first.id);
    expect(host.attentionRequests, 1);
    expect(host.badge, 1);
    expect(host.trays.last!.waiting, isEmpty);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a plan waiting is said as such', (tester) async {
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    start(tester);
    link.say('a', [_session('one', LinkSessionStatus.needsInput, excerpt: '')]);
    await tester.pump();
    expect(
      host.notifications.single.body,
      englishLocalizations.attentionPlanReady,
    );
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('says nothing of a quiet turn, but of what it asks', (
    tester,
  ) async {
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    start(tester);
    link.say('a', [_session('one', LinkSessionStatus.idle, quiet: true)]);
    await tester.pump();
    expect(host.notifications, isEmpty);
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    link.say('a', [_session('one', LinkSessionStatus.needsInput, quiet: true)]);
    await tester.pump();
    expect(host.notifications.single.body, 'Needs your input');
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a turn over with a command still going is done once', (
    tester,
  ) async {
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    start(tester);
    link.say('a', [
      _session(
        'one',
        LinkSessionStatus.running,
        unread: true,
        excerpt: 'The server is up.',
      ),
    ]);
    await tester.pump();
    expect(host.notifications.single.body, 'Finished · The server is up.');
    expect(host.badge, 1);
    // The command ends.
    link.say('a', [
      _session(
        'one',
        LinkSessionStatus.idle,
        unread: true,
        excerpt: 'The server is up.',
      ),
    ]);
    await tester.pump();
    expect(host.notifications, hasLength(1));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('reconnecting tells nothing of what was, only of what follows', (
    tester,
  ) async {
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    start(tester);
    link.drop('a');
    await tester.pump();
    link.say('a', [_session('one', LinkSessionStatus.needsInput)]);
    await tester.pump();
    expect(host.notifications, isEmpty);
    expect(host.badge, 1);

    // Gone and back again is a conversation new to the list.
    link.say('a', []);
    await tester.pump();
    expect(host.badge, 0);
    link.say('a', [_session('one', LinkSessionStatus.idle)]);
    await tester.pump();
    expect(host.notifications, isEmpty);

    link.say('a', [_session('one', LinkSessionStatus.running)]);
    link.say('a', [_session('one', LinkSessionStatus.idle)]);
    await tester.pump();
    expect(host.notifications.single.body, 'Finished');
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('not told of the one looked at, per the settings', (
    tester,
  ) async {
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    start(tester);
    viewing = ('a', 'one');
    link.say('a', [_session('one', LinkSessionStatus.needsInput)]);
    await tester.pump();
    expect(host.notifications, isEmpty);

    // The window behind: told.
    focused = false;
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    link.say('a', [_session('one', LinkSessionStatus.needsInput)]);
    await tester.pump();
    expect(host.notifications, hasLength(1));

    focused = true;
    settings = const AttentionSettings(when: NotifyWhen.always);
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    link.say('a', [_session('one', LinkSessionStatus.needsInput)]);
    await tester.pump();
    expect(host.notifications, hasLength(2));

    settings = const AttentionSettings(enabled: false);
    viewing = null;
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    link.say('a', [_session('one', LinkSessionStatus.needsInput)]);
    await tester.pump();
    expect(host.notifications, hasLength(2));
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('a click opens that computer\'s conversation', (tester) async {
    link.hosts = [_desktop('a', 'Studio'), _desktop('b', 'Office')];
    link.say('a', [_session('one', LinkSessionStatus.running)]);
    link.say('b', [_session('one', LinkSessionStatus.running)]);
    start(tester);
    link.say('b', [_session('one', LinkSessionStatus.needsInput)]);
    await tester.pump();
    expect(host.notifications.single.title, 'one · Office');
    // From the notification, and from the tray's menu.
    host.openHandler!(host.notifications.single.id);
    host.openHandler!(host.trays.last!.waiting.single.id);
    expect(opened, [('b', 'one'), ('b', 'one')]);
    await tester.pump(const Duration(seconds: 5));
  });
}

SessionSummary _session(
  String id,
  LinkSessionStatus status, {
  bool unread = false,
  bool quiet = false,
  String? excerpt,
}) => SessionSummary(
  id: id,
  project: '/project',
  title: id,
  updatedAt: DateTime(2026),
  status: status,
  unread: unread,
  quiet: quiet,
  excerpt: excerpt,
);

const _device = DeviceInfo(name: 'Studio', kind: 'mac', system: 'macOS');

LinkedDesktop _desktop(String id, String name) =>
    LinkedDesktop(id, DeviceInfo(name: name, kind: 'mac', system: 'macOS'));

/// The computers linked to, as their lists come in.
class _Link extends ChangeNotifier implements DesktopLink {
  @override
  List<LinkedDesktop> hosts = [_desktop('a', 'Studio')];

  final _states = <String, LinkState>{};

  @override
  LinkState? stateOf(String id) => _states[id];

  @override
  LinkedDesktop? get host => null;

  @override
  DesktopSession? get session => null;

  void say(String id, List<SessionSummary> sessions) {
    _states[id] = LinkState(device: _device, sessions: sessions);
    notifyListeners();
  }

  void drop(String id) {
    _states.remove(id);
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Host implements AttentionHost {
  final notifications = <({String id, String title, String body})>[];
  final sounds = <Object>[];
  int attentionRequests = 0;
  int? badge;
  final trays = <TrayState?>[];
  void Function(String? id)? openHandler;

  @override
  Future<void> notify({
    required String id,
    required String title,
    required String body,
  }) async => notifications.add((id: id, title: title, body: body));

  @override
  Future<void> playSound({String? path, Uint8List? bytes}) async =>
      sounds.add(path ?? bytes!);

  @override
  Future<void> requestAttention() async => attentionRequests++;

  @override
  Future<void> setBadge(int count) async => badge = count;

  @override
  Future<bool> setTray(TrayState? state) async {
    trays.add(state);
    return true;
  }

  @override
  Future<bool> ensureTray() async => true;

  @override
  Future<void> quit() async {}

  @override
  Future<String?> pickSound() async => null;

  @override
  set onOpen(void Function(String? id)? handler) => openHandler = handler;
}
