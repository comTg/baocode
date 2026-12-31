import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:baocode/icons/project_icon.dart';
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/main.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/remote/remote_files.dart';
import 'package:baocode/sidebar/sidebar.dart';
import 'package:baocode/theme/codicons.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';

import 'workspace_test.dart' show claude;

Future<Workspace> pumpLoaded(
  WidgetTester tester, {
  PreferenceStore? preferences,
  KernelDescriptor? kernel,
}) async {
  tester.view.physicalSize = const Size(1400, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final workspace = Workspace(
    kernels: [kernel ?? claude],
    preferences: preferences,
  );
  await tester.pumpWidget(BaoCodeApp(workspace: workspace));
  await tester.runAsync(workspace.load);
  await tester.pump();
  return workspace;
}

Finder inSidebar(Finder finder) =>
    find.descendant(of: find.byType(Sidebar), matching: finder);

/// Claude Code's sessions, none kept; the folders asked for, in order.
class _AskedCatalog implements SessionCatalog {
  final List<String> asked = [];

  @override
  Future<List<ProjectRecord>> projects() async => const [];

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async {
    asked.add(cwd);
    return const [];
  }

  @override
  Future<void> delete(String id) async {}
}

/// The sidebar lists this machine's projects, or an SSH host's: switched
/// between under its heading once there is a host.
void main() {
  testWidgets('no host: the heading is as it was', (tester) async {
    final workspace = await pumpLoaded(tester);
    expect(workspace.sshHosts, isEmpty);
    expect(inSidebar(find.text('Agents')), findsOneWidget);
    expect(inSidebar(find.text('This Computer')), findsNothing);
  });

  testWidgets('Open Project row is not shown in the sidebar', (tester) async {
    final workspace = await pumpLoaded(tester);
    expect(inSidebar(find.text('Open Project')), findsNothing);

    workspace.addSshHost('box');
    workspace.sidebarHost = 'box';
    await tester.pump();
    expect(inSidebar(find.text('Open Project')), findsNothing);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('a folder opened on a host: the sidebar lists that host, and '
      'this machine once switched back', (tester) async {
    final workspace = await pumpLoaded(tester);
    await workspace.openFolder('ssh://dev/srv/app');
    await tester.pump();
    expect(workspace.sshHosts, ['dev']);
    // Where the agent picked is.
    expect(workspace.sidebarHost, 'dev');
    expect(inSidebar(find.text('Agents')), findsNothing);
    expect(inSidebar(find.text('dev')), findsOneWidget);
    expect(inSidebar(find.text('app')), findsOneWidget);
    expect(inSidebar(find.text('project')), findsNothing);

    workspace.sidebarHost = null;
    await tester.pump();
    expect(inSidebar(find.text('This Computer')), findsOneWidget);
    expect(inSidebar(find.text('project')), findsOneWidget);
    expect(inSidebar(find.text('app')), findsNothing);

    // A new agent is where the sidebar lists.
    expect(workspace.create().project.path, '/tmp/project');
  });

  testWidgets('the menu switches; a host with no project offers a folder '
      'there', (tester) async {
    final workspace = await pumpLoaded(tester);
    workspace.addSshHost('box');
    await tester.pump();
    expect(workspace.sidebarHost, isNull);

    await tester.tap(inSidebar(find.text('This Computer')));
    await tester.pump();
    expect(find.text('box'), findsOneWidget);
    await tester.tap(find.text('box'));
    await tester.pump();
    expect(workspace.sidebarHost, 'box');
    expect(inSidebar(find.text('No projects on box yet.')), findsOneWidget);
  });

  testWidgets('starring does not select or dismiss; shortcuts keep their order '
      'and the selected host survives removing the last star', (tester) async {
    final store = MemoryPreferenceStore();
    var workspace = await pumpLoaded(tester, preferences: store);
    workspace.addSshHost('dev');
    workspace.addSshHost('box');
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await tester.pump();
    await tester.tap(inSidebar(find.text('This Computer')));
    await tester.pumpAndSettle();
    expect(find.byIcon(Codicons.starEmpty), findsNothing);
    for (final name in ['box', 'dev']) {
      await mouse.moveTo(tester.getCenter(find.text(name).last));
      await tester.pump();
      await tester.tap(find.byIcon(Codicons.starEmpty));
      await tester.pumpAndSettle();
      expect(workspace.sidebarHost, isNull);
      expect(workspace.sidebarAllHosts, isFalse);
    }
    expect(find.byIcon(Codicons.starFull), findsNWidgets(2));
    expect(workspace.favoriteHosts.toList(), ['ssh:box', 'ssh:dev']);
    // Tap the shortcut above the menu, not the identically named menu row.
    final shortcut = inSidebar(find.text('box')).first;
    expect(
      tester.getCenter(shortcut).dy,
      lessThan(tester.getCenter(find.byIcon(Codicons.starFull).first).dy),
    );
    await tester.tap(shortcut);
    await tester.pumpAndSettle();
    expect(find.byIcon(Codicons.starFull), findsNothing);
    expect(workspace.sidebarHost, 'box');
    workspace.sidebarHost = null;
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    workspace = await pumpLoaded(tester, preferences: store);
    expect(workspace.favoriteHosts.toList(), ['ssh:box', 'ssh:dev']);
    await tester.tap(inSidebar(find.text('box')));
    await tester.pumpAndSettle();
    expect(workspace.sidebarHost, 'box');
    workspace.removeSshHost('dev');
    await tester.pump();
    expect(workspace.favoriteHosts, {'ssh:box'});
    await tester.tap(
      inSidebar(find.byIcon(Icons.keyboard_arrow_down_rounded)).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Codicons.starFull));
    await tester.pumpAndSettle();
    expect(workspace.favoriteHosts, isEmpty);
    expect(workspace.sidebarHost, 'box');
    expect(find.text('Remove Host'), findsOneWidget);
    await tester.tapAt(const Offset(800, 400));
    await tester.pumpAndSettle();
    expect(inSidebar(find.text('box')), findsOneWidget);
    expect(inSidebar(find.text('This Computer')), findsNothing);
  });

  testWidgets('narrow shortcuts keep the active host and offer overflow in '
      'the menu', (tester) async {
    final workspace = Workspace(kernels: [claude]);
    addTearDown(workspace.dispose);
    for (final name in [
      'one',
      'two',
      'three',
      'a-long-name-for-the-selected-host',
    ]) {
      workspace.addSshHost(name);
      workspace.setFavoriteHost('ssh:$name', true);
    }
    workspace.sidebarHost = workspace.sshHosts.last;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 200,
            child: Sidebar(workspace: workspace, onCollapse: () {}),
          ),
        ),
      ),
    );
    // The starred ones are tabs, with no computer paired.
    expect(inSidebar(find.bySemanticsLabel('This Computer')), findsOneWidget);
    expect(inSidebar(find.text(workspace.sidebarHost!)), findsOneWidget);
    expect(inSidebar(find.text('one')), findsNothing);
    await tester.tap(
      inSidebar(find.byIcon(Icons.keyboard_arrow_down_rounded)).first,
    );
    await tester.pumpAndSettle();
    expect(find.byIcon(Codicons.starFull), findsNWidgets(4));
    await tester.tap(find.text('one'));
    await tester.pumpAndSettle();
    expect(workspace.sidebarHost, 'one');
    expect(inSidebar(find.text('one')), findsOneWidget);
  });

  testWidgets('a starred host keeps its tab as the sidebar narrows: All and '
      'this computer are icons first, then it is its initial', (tester) async {
    final workspace = Workspace(kernels: [claude]);
    addTearDown(workspace.dispose);
    for (final name in ['white', 'black']) {
      workspace.addSshHost(name);
      workspace.setFavoriteHost('ssh:$name', true);
    }
    Future<void> pump(double width) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: width,
            child: Sidebar(workspace: workspace, onCollapse: () {}),
          ),
        ),
      ),
    );
    Finder text(String label) => inSidebar(find.text(label));

    await pump(520);
    for (final label in ['All', 'This Computer', 'white', 'black']) {
      expect(text(label), findsOneWidget, reason: label);
    }
    // Each narrower, never the tab gone while another has its name.
    for (var width = 510.0; width >= 250; width -= 10) {
      await pump(width);
      expect(tester.takeException(), isNull);
      expect(
        inSidebar(find.bySemanticsLabel('black')),
        findsOneWidget,
        reason: '$width',
      );
      if (text('black').evaluate().isEmpty) {
        expect(text('b'), findsOneWidget, reason: '$width');
        expect(text('All'), findsNothing, reason: '$width');
        expect(text('This Computer'), findsNothing, reason: '$width');
      }
    }
    expect(text('b'), findsOneWidget);
    await tester.tap(text('b'));
    await tester.pumpAndSettle();
    expect(workspace.sidebarHost, 'black');
    expect(text('black'), findsOneWidget);
    expect(text('w'), findsOneWidget);
  });

  testWidgets('more hosts than the window is tall scroll in the menu', (
    tester,
  ) async {
    final workspace = await pumpLoaded(tester);
    for (var i = 1; i <= 30; i++) {
      workspace.addSshHost('host-$i');
    }
    tester.view.physicalSize = const Size(1400, 500);
    await tester.pump();
    await tester.tap(inSidebar(find.text('This Computer')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final last = find.text('host-30');
    await tester.ensureVisible(last);
    await tester.pumpAndSettle();
    await tester.tap(last);
    await tester.pumpAndSettle();
    expect(workspace.sidebarHost, 'host-30');
  });

  testWidgets("a host's connection edited from its menu, kept between "
      "runs; not one of ~/.ssh/config's", (tester) async {
    final configHosts = defaultRemoteConfigHosts;
    final secrets = SecretStore.instance;
    defaultRemoteConfigHosts = () async => ['dev'];
    SecretStore.instance = MemorySecretStore();
    addTearDown(() {
      defaultRemoteConfigHosts = configHosts;
      SecretStore.instance = secrets;
    });
    final store = MemoryPreferenceStore();
    var workspace = await pumpLoaded(tester, preferences: store);
    workspace.addSshHost('dev');
    workspace.addSshHost('root@box');
    workspace.sidebarHost = 'dev';
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pump();
    await tester.tap(inSidebar(find.text('dev')));
    await tester.pump();
    expect(find.text('Edit Connection...'), findsNothing);
    await tester.tap(find.text('root@box').last);
    await tester.pump();

    // The heading's.
    await tester.tap(inSidebar(find.text('root@box')).first);
    await tester.pump();
    await tester.tap(find.text('Edit Connection...'));
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(find.text('Edit root@box'), findsOneWidget);
    await tester.enterText(find.text('box'), '10.0.0.7');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(workspace.sshServers['root@box']?.address, 'root@10.0.0.7');

    await tester.pumpWidget(const SizedBox());
    workspace = await pumpLoaded(tester, preferences: store);
    expect(workspace.sshServers['root@box']?.hostName, '10.0.0.7');
  });

  testWidgets('All lists every host\'s projects together, and is kept '
      'between runs', (tester) async {
    final store = MemoryPreferenceStore();
    var workspace = await pumpLoaded(tester, preferences: store);
    await workspace.openFolder('ssh://dev/srv/app');
    await tester.pump();
    expect(inSidebar(find.text('project')), findsNothing);

    await tester.tap(inSidebar(find.text('dev')));
    await tester.pump();
    await tester.tap(find.text('All'));
    await tester.pump();
    expect(workspace.sidebarAllHosts, isTrue);
    expect(workspace.sidebarHost, isNull);
    expect(inSidebar(find.text('All')), findsWidgets);
    expect(inSidebar(find.text('project')), findsOneWidget);
    expect(inSidebar(find.text('app · dev')), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    workspace = await pumpLoaded(tester, preferences: store);
    expect(workspace.sidebarAllHosts, isTrue);

    // A host picked: that one alone again.
    workspace.sidebarHost = 'dev';
    await tester.pump();
    expect(workspace.sidebarAllHosts, isFalse);
    expect(inSidebar(find.text('project')), findsNothing);
  });

  testWidgets('hosts and the one switched to are kept between runs; a host '
      'removed takes its projects off the sidebar', (tester) async {
    final store = MemoryPreferenceStore();
    var workspace = await pumpLoaded(tester, preferences: store);
    await workspace.openFolder('ssh://dev/srv/app');
    workspace.addSshHost('box');
    workspace.sidebarHost = 'box';
    await tester.pump();

    await tester.pumpWidget(const SizedBox());
    workspace = await pumpLoaded(tester, preferences: store);
    expect(workspace.sshHosts, ['dev', 'box']);

    workspace.sidebarHost = 'dev';
    workspace.removeSshHost('dev');
    await tester.pump();
    expect(workspace.sshHosts, ['box']);
    expect(workspace.sidebarHost, isNull);
    final app = workspace.projects.firstWhere((p) => p.host == 'dev');
    expect(workspace.isHidden(app), isTrue);

    // Added again: its projects back.
    workspace.addSshHost('dev');
    expect(workspace.isHidden(app), isFalse);
    expect(workspace.sshHosts, ['box', 'dev']);
  });

  testWidgets('a host removed is not connected to as the app starts (no '
      'sign-in asked each time); added back, its projects are listed', (
    tester,
  ) async {
    final store = MemoryPreferenceStore();
    var workspace = await pumpLoaded(tester, preferences: store);
    await workspace.openFolder('ssh://dev/srv/app');
    await workspace.openFolder('ssh://box/srv/web');
    workspace.removeSshHost('dev');
    await tester.pump();

    await tester.pumpWidget(const SizedBox());
    final catalog = _AskedCatalog();
    workspace = await pumpLoaded(
      tester,
      preferences: store,
      kernel: KernelDescriptor(
        id: claude.id,
        label: claude.label,
        icon: claude.icon,
        description: claude.description,
        catalog: catalog,
        create: claude.create,
      ),
    );
    expect(catalog.asked, ['ssh://box/srv/web']);

    workspace.addSshHost('dev');
    expect(catalog.asked, ['ssh://box/srv/web', 'ssh://dev/srv/app']);
    // Once only.
    workspace.removeSshHost('dev');
    workspace.addSshHost('dev');
    expect(catalog.asked, hasLength(2));
  });

  testWidgets('a project taken off a host stays off as the host is '
      'connected to again; and as the host is removed and added back', (
    tester,
  ) async {
    final workspace = await pumpLoaded(tester);
    await workspace.openFolder('ssh://wsl+Ubuntu/home/me/app');
    await workspace.openFolder('ssh://wsl+Ubuntu/home/me/lib');
    final app = workspace.projects.firstWhere((p) => p.name == 'app');
    final lib = workspace.projects.firstWhere((p) => p.name == 'lib');
    workspace.hideProject(app);

    // Another project there opened: connected again.
    workspace.addSshHost('wsl+Ubuntu');
    expect(workspace.isHidden(app), isTrue);

    workspace.removeSshHost('wsl+Ubuntu');
    expect(workspace.isHidden(lib), isTrue);
    workspace.addSshHost('wsl+Ubuntu');
    expect(workspace.isHidden(lib), isFalse);
    expect(workspace.isHidden(app), isTrue);
  });

  testWidgets('a host is renamed in the heading, given an icon; both kept '
      'between runs', (tester) async {
    final store = MemoryPreferenceStore();
    var workspace = await pumpLoaded(tester, preferences: store);
    workspace
      ..addSshHost('dev@localhost:2222')
      ..sidebarHost = 'dev@localhost:2222';
    await tester.pump();

    await tester.tap(inSidebar(find.text('dev@localhost:2222')));
    await tester.pump();
    await tester.tap(find.text('Rename Host'));
    await tester.pump();
    await tester.pump();
    await tester.enterText(inSidebar(find.byType(EditableText)), 'Ubuntu');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(workspace.hostLabel('dev@localhost:2222'), 'Ubuntu');
    expect(inSidebar(find.text('Ubuntu')), findsOneWidget);

    workspace.setIcon(
      workspace.hostIconProject('dev@localhost:2222'),
      const EmojiIcon('🐧'),
    );

    await tester.pumpWidget(const SizedBox());
    workspace = await pumpLoaded(tester, preferences: store);
    expect(workspace.hostLabel('dev@localhost:2222'), 'Ubuntu');
    expect(
      workspace.iconOf(workspace.hostIconProject('dev@localhost:2222')),
      const EmojiIcon('🐧'),
    );

    // Its own name again.
    workspace.renameHost('dev@localhost:2222', '  ');
    expect(workspace.hostLabel('dev@localhost:2222'), 'dev@localhost:2222');
  });

  testWidgets('archived agents are counted where the sidebar lists', (
    tester,
  ) async {
    final workspace = await pumpLoaded(tester);
    final local = workspace.threads.firstWhere(
      (thread) => thread.record != null,
    );
    workspace.setArchived(local, true);
    await workspace.openFolder('ssh://dev/srv/app');
    await tester.pump();
    expect(workspace.sidebarHost, 'dev');
    expect(inSidebar(find.textContaining('Archived')), findsNothing);

    workspace.sidebarHost = null;
    await tester.pump();
    expect(inSidebar(find.textContaining('Archived')), findsOneWidget);
  });
}
