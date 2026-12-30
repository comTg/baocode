import 'package:bao_link/bao_link.dart';
import 'package:baocode/base/give_way_row.dart';
import 'package:baocode/link/desktop_link.dart';
import 'package:baocode/sidebar/sidebar.dart';
import 'package:baocode/sidebar/sidebar_attention.dart';
import 'package:baocode/sidebar/sidebar_menu.dart';
import 'package:baocode/workspace/preference_store.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeDesktopLink extends DesktopLink {
  _FakeDesktopLink({
    required this.hostList,
    required this.states,
    this.filtered,
    this.active,
  }) : super(
         connect: (_) async => throw UnimplementedError(),
         identity: () => throw UnimplementedError(),
         device: () => const DeviceInfo(name: '', kind: 'mac', system: 'macOS'),
         save: () async {},
       );

  final List<LinkedDesktop> hostList;
  final Map<String, LinkState> states;
  LinkedDesktop? filtered;
  LinkedDesktop? active;

  @override
  void selectHost(String? id) {
    filtered = active = id == null
        ? null
        : hostList.singleWhere((host) => host.id == id);
    notifyListeners();
  }

  final opened = <(String, String)>[];

  @override
  List<LinkedDesktop> get hosts => hostList;

  @override
  LinkedDesktop? get filteredHost => filtered;

  @override
  LinkedDesktop? get host => active;

  @override
  LinkState? get state => switch (active) {
    final host? => states[host.id],
    null => null,
  };

  @override
  LinkState? stateOf(String id) => states[id];

  @override
  bool get canCreateSession => false;

  @override
  bool canCreateSessionOn(String id) => false;

  @override
  void openSessionOn(String hostId, String sessionId) {
    opened.add((hostId, sessionId));
  }

  @override
  void openSession(String sessionId) {
    if (active case final host?) opened.add((host.id, sessionId));
  }

  void show(String sessionId) {
    session = DesktopSession(sessionId);
    notifyListeners();
  }
}

SessionSummary _session(
  String id, {
  required String project,
  required String title,
  required DateTime updatedAt,
  String? parentId,
  int? asideOrder,
  LinkSessionStatus status = LinkSessionStatus.idle,
  bool unread = false,
}) => SessionSummary(
  id: id,
  project: project,
  title: title,
  updatedAt: updatedAt,
  parentId: parentId,
  asideOrder: asideOrder,
  status: status,
  unread: unread,
);

LinkedDesktop _host(String id, String name) =>
    LinkedDesktop(id, DeviceInfo(name: name, kind: 'mac', system: 'macOS'));

const _projectPath = '/p';

Future<Workspace> _pump(
  WidgetTester tester,
  _FakeDesktopLink link, {
  bool allHosts = true,
  PreferenceStore? preferences,
}) async {
  tester.view.physicalSize = const Size(800, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final workspace = Workspace(preferences: preferences);
  if (preferences != null) await tester.runAsync(workspace.load);
  if (allHosts) workspace.sidebarAllHosts = true;
  addTearDown(workspace.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.centerLeft,
          child: SizedBox(
            width: 320,
            height: 900,
            child: ListenableBuilder(
              listenable: link,
              builder: (context, _) => Sidebar(
                workspace: workspace,
                linkedDesktop: link,
                onCollapse: () {},
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
  return workspace;
}

Finder _inSidebar(Finder finder) =>
    find.descendant(of: find.byType(Sidebar), matching: finder);

double _left(WidgetTester tester, String title) =>
    tester.getTopLeft(_inSidebar(find.text(title))).dx;

double _top(WidgetTester tester, String title) =>
    tester.getTopLeft(_inSidebar(find.text(title))).dy;

void main() {
  final base = DateTime(2026, 1, 1, 12);

  for (final width in [200.0, 260.0, 320.0, 420.0]) {
    testWidgets(
      'device tabs stay on the left and tools on the right at width $width',
      (tester) async {
        final host = _host('desk', 'Studio');
        final link = _FakeDesktopLink(hostList: [host], states: {});
        final workspace = Workspace(
          projects: const [
            Project('Alpha', '/alpha'),
            Project('Beta', '/beta'),
          ],
        )..setFavoriteHost('desktop:desk', true);
        addTearDown(workspace.dispose);
        addTearDown(link.dispose);
        var openedSkills = false;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.centerLeft,
                child: SizedBox(
                  width: width,
                  child: ListenableBuilder(
                    listenable: link,
                    builder: (context, _) => Sidebar(
                      workspace: workspace,
                      linkedDesktop: link,
                      onConnectDesktop: () {},
                      leaveLinkedDesktop: () => link.selectHost(null),
                      onOpenFolder: () {},
                      onCustomize: () => openedSkills = true,
                      onSchedules: () {},
                      onStash: () {},
                      onCollapse: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        final remote = _inSidebar(find.text('Studio'));
        final local = _inSidebar(find.bySemanticsLabel('This Computer'));
        final menu = find.ancestor(
          of: remote,
          matching: find.byType(SidebarMenu),
        );
        final bounds = tester.getRect(menu);
        final bell = find.byKey(sidebarAttentionButtonKey);
        final collapse = _inSidebar(find.bySemanticsLabel('Collapse All'));
        final toolbar = find
            .ancestor(of: bell, matching: find.byType(GiveWayRow))
            .first;
        final grouping = find
            .descendant(of: toolbar, matching: find.byType(SidebarMenu))
            .last;
        expect(bounds.left, 8);
        expect(bounds.right, lessThanOrEqualTo(tester.getTopLeft(bell).dx));
        expect(
          tester.getCenter(bell).dx,
          lessThan(tester.getCenter(collapse).dx),
        );
        expect(
          tester.getCenter(collapse).dx,
          lessThan(tester.getCenter(grouping).dx),
        );
        expect(tester.getTopRight(grouping).dx, width - 6);
        final toolbarRect = tester.getRect(toolbar);
        final buttons = [local, remote, bell];
        final navigation = [
          for (final label in ['New Chat', 'Skills', 'Schedules', 'Stash'])
            _inSidebar(find.text(label)),
        ];
        final original = [
          for (final row in [...buttons, ...navigation]) tester.getCenter(row),
        ];
        void checkPositions() {
          expect(tester.getRect(menu), bounds);
          expect([
            for (final button in buttons) tester.getCenter(button),
          ], original.take(buttons.length).toList());
        }

        await tester.tap(remote);
        await tester.pumpAndSettle();
        expect(link.filteredHost, host);
        checkPositions();
        expect([
          for (final row in navigation) tester.getCenter(row),
        ], original.skip(buttons.length).toList());
        await tester.tap(_inSidebar(find.bySemanticsLabel('Search')));
        await tester.pumpAndSettle();
        final field = _inSidebar(find.byType(TextField));
        expect(field, findsOneWidget);
        // Over the toolbar, which keeps its place: nothing moves for it.
        expect(tester.getRect(toolbar), toolbarRect);
        expect(tester.getCenter(field).dy, toolbarRect.center.dy);
        expect(
          tester.getSize(field).height,
          lessThanOrEqualTo(toolbarRect.height),
        );
        await tester.tap(_inSidebar(find.bySemanticsLabel('Close the search')));
        await tester.pumpAndSettle();
        expect(field, findsNothing);
        checkPositions();
        await tester.tapAt(original.first);
        await tester.pumpAndSettle();
        expect(link.filteredHost, isNull);
        checkPositions();
        await tester.tapAt(original[1]);
        await tester.pumpAndSettle();
        await tester.tap(_inSidebar(find.text('Skills')));
        await tester.pumpAndSettle();
        expect(openedSkills, isTrue);
        expect(link.filteredHost, isNull);
      },
    );
  }

  testWidgets('merged view lists asides under their parent, the last active '
      'first', (tester) async {
    final host = _host('host-a', 'Studio');
    final link = _FakeDesktopLink(
      hostList: [host],
      states: {
        host.id: LinkState(
          device: host.device,
          projects: const [
            ProjectInfo(id: _projectPath, name: 'Alpha', path: _projectPath),
            ProjectInfo(id: 'beta', name: 'Beta', path: '/beta'),
          ],
          sessions: [
            _session(
              'child-later',
              project: _projectPath,
              title: 'Later Child',
              updatedAt: base.add(const Duration(minutes: 10)),
              parentId: 'parent',
              asideOrder: 1,
            ),
            _session(
              'parent',
              project: _projectPath,
              title: 'Parent',
              updatedAt: base,
            ),
            _session(
              'newer',
              project: _projectPath,
              title: 'Newer Root',
              updatedAt: base.add(const Duration(minutes: 20)),
            ),
            _session(
              'child-first',
              project: 'beta',
              title: 'First Child',
              updatedAt: base.add(const Duration(minutes: 5)),
              parentId: 'parent',
              asideOrder: 0,
            ),
            _session(
              'child-last',
              project: _projectPath,
              title: 'Last Child',
              updatedAt: base.add(const Duration(minutes: 7)),
              parentId: 'parent',
              asideOrder: 2,
            ),
          ],
        ),
      },
    );
    await _pump(tester, link);

    expect(_inSidebar(find.text('Newer Root')), findsOneWidget);
    expect(_inSidebar(find.text('Parent')), findsOneWidget);
    expect(_inSidebar(find.textContaining('First Child')), findsOneWidget);
    expect(_inSidebar(find.text('Later Child')), findsOneWidget);
    expect(_top(tester, 'Newer Root'), lessThan(_top(tester, 'Parent')));
    double topOf(String t) =>
        tester.getTopLeft(_inSidebar(find.textContaining(t))).dy;
    expect(_top(tester, 'Parent'), lessThan(_top(tester, 'Later Child')));
    expect(_top(tester, 'Later Child'), lessThan(_top(tester, 'Last Child')));
    expect(_top(tester, 'Last Child'), lessThan(topOf('First Child')));
    expect(_left(tester, 'Later Child') - _left(tester, 'Parent'), 16.0);
    expect(_inSidebar(find.textContaining('Beta · Studio')), findsNWidgets(2));
    await tester.tap(_inSidebar(find.textContaining('First Child')));
    await tester.pump();
    expect(link.opened, [('host-a', 'child-first')]);
  });

  testWidgets('host view nests cross-project asides, then filters before '
      'nesting', (tester) async {
    final host = _host('host-a', 'Studio');
    final link = _FakeDesktopLink(
      hostList: [host],
      filtered: host,
      active: host,
      states: {
        host.id: LinkState(
          device: host.device,
          projects: const [
            ProjectInfo(id: 'alpha', name: 'Alpha', path: '/alpha'),
            ProjectInfo(id: 'beta', name: 'Beta', path: '/beta'),
            ProjectInfo(id: 'gamma', name: 'Gamma', path: '/gamma'),
          ],
          sessions: [
            _session(
              'child',
              project: 'beta',
              title: 'Child Task',
              updatedAt: base.add(const Duration(minutes: 5)),
              parentId: 'parent',
              asideOrder: 0,
            ),
            _session(
              'parent',
              project: 'alpha',
              title: 'Parent Task',
              updatedAt: base,
            ),
          ],
        ),
      },
    );
    await _pump(tester, link, allHosts: false);

    expect(_inSidebar(find.text('Parent Task')), findsOneWidget);
    expect(_inSidebar(find.textContaining('Child Task')), findsOneWidget);
    expect(_inSidebar(find.text('Beta')), findsOneWidget);
    expect(_inSidebar(find.text('Gamma')), findsOneWidget);

    await tester.tap(_inSidebar(find.bySemanticsLabel('Search')));
    await tester.pump();
    final field = _inSidebar(find.byType(TextField));
    await tester.enterText(field, 'Child');
    await tester.pump();
    expect(_inSidebar(find.text('Parent Task')), findsNothing);
    expect(_inSidebar(find.textContaining('Child Task')), findsOneWidget);
    expect(_inSidebar(find.text('Beta')), findsOneWidget);
    expect(_inSidebar(find.text('Alpha')), findsNothing);
    expect(_inSidebar(find.text('Gamma')), findsNothing);

    await tester.enterText(field, 'Parent');
    await tester.pump();
    expect(_inSidebar(find.text('Parent Task')), findsOneWidget);
    expect(_inSidebar(find.text('Child Task')), findsNothing);
    expect(_inSidebar(find.text('Alpha')), findsOneWidget);
    expect(_inSidebar(find.text('Beta')), findsNothing);
    expect(_inSidebar(find.text('Gamma')), findsNothing);

    await tester.enterText(field, 'Gam');
    await tester.pump();
    expect(_inSidebar(find.text('Gamma')), findsOneWidget);
    expect(_inSidebar(find.text('Parent Task')), findsNothing);
    expect(_inSidebar(find.text('Child Task')), findsNothing);
    expect(_inSidebar(find.text('Alpha')), findsNothing);
    expect(_inSidebar(find.text('Beta')), findsNothing);
  });

  testWidgets('orphans stay top-level and hosts never share parent ids', (
    tester,
  ) async {
    final a = _host('host-a', 'Studio');
    final b = _host('host-b', 'Laptop');
    final link = _FakeDesktopLink(
      hostList: [a, b],
      states: {
        a.id: LinkState(
          device: a.device,
          projects: const [
            ProjectInfo(id: 'alpha', name: 'Alpha', path: '/alpha'),
          ],
          sessions: [
            _session(
              'shared',
              project: 'alpha',
              title: 'A Root',
              updatedAt: base.add(const Duration(minutes: 5)),
            ),
            _session(
              'orphan',
              project: 'alpha',
              title: 'A Orphan',
              updatedAt: base.add(const Duration(minutes: 2)),
              parentId: 'gone',
            ),
            _session(
              'a-kid',
              project: 'alpha',
              title: 'A Kid',
              updatedAt: base.add(const Duration(minutes: 4)),
              parentId: 'shared',
              asideOrder: 0,
            ),
            _session(
              'a-stray',
              project: 'alpha',
              title: 'A Stray',
              updatedAt: base.add(const Duration(minutes: 3)),
              parentId: 'b-only',
              asideOrder: 0,
            ),
            _session(
              'loop-a',
              project: 'alpha',
              title: 'A Loop A',
              updatedAt: base.add(const Duration(minutes: 2)),
              parentId: 'loop-b',
            ),
            _session(
              'loop-b',
              project: 'alpha',
              title: 'A Loop B',
              updatedAt: base.add(const Duration(minutes: 1)),
              parentId: 'loop-a',
            ),
          ],
        ),
        b.id: LinkState(
          device: b.device,
          projects: const [
            ProjectInfo(id: 'beta', name: 'Beta', path: '/beta'),
          ],
          sessions: [
            _session(
              'shared',
              project: 'beta',
              title: 'B Root',
              updatedAt: base,
            ),
            _session(
              'b-only',
              project: 'beta',
              title: 'B Only Parent',
              updatedAt: base.add(const Duration(minutes: 1)),
            ),
            _session(
              'b-kid',
              project: 'beta',
              title: 'B Kid',
              updatedAt: base.add(const Duration(minutes: 3)),
              parentId: 'shared',
              asideOrder: 0,
            ),
          ],
        ),
      },
    );
    await _pump(tester, link);

    for (final title in [
      'A Root',
      'A Kid',
      'A Orphan',
      'A Stray',
      'A Loop A',
      'A Loop B',
      'B Root',
      'B Only Parent',
      'B Kid',
    ]) {
      expect(_inSidebar(find.text(title)), findsOneWidget, reason: title);
    }
    expect(_top(tester, 'A Root'), lessThan(_top(tester, 'A Kid')));
    expect(_left(tester, 'A Kid') - _left(tester, 'A Root'), 16.0);
    expect(_top(tester, 'B Root'), lessThan(_top(tester, 'B Kid')));
    expect(_left(tester, 'B Kid') - _left(tester, 'B Root'), 16.0);
    expect(_left(tester, 'A Orphan'), _left(tester, 'A Root'));
    expect(_left(tester, 'A Stray'), _left(tester, 'A Root'));
    expect(_left(tester, 'A Loop A'), _left(tester, 'A Root'));
    expect(_left(tester, 'A Loop B'), _left(tester, 'A Root'));
    await tester.tap(_inSidebar(find.text('B Kid')));
    await tester.pump();
    expect(link.opened, [('host-b', 'b-kid')]);
  });

  testWidgets('a running child keeps its parent before Show more, counted by '
      'root', (tester) async {
    final host = _host('host-a', 'Studio');
    final sessions = [
      for (var i = 1; i <= 7; i++)
        _session(
          'root-$i',
          project: _projectPath,
          title: 'Root $i',
          updatedAt: base.subtract(Duration(minutes: i)),
          unread: i == 6,
        ),
      _session(
        'child',
        project: _projectPath,
        title: 'Running Child',
        updatedAt: base.subtract(const Duration(hours: 1)),
        parentId: 'root-7',
        asideOrder: 0,
        status: LinkSessionStatus.running,
      ),
    ];
    final link = _FakeDesktopLink(
      hostList: [host],
      filtered: host,
      active: host,
      states: {
        host.id: LinkState(
          device: host.device,
          projects: const [
            ProjectInfo(id: _projectPath, name: 'Alpha', path: _projectPath),
          ],
          sessions: sessions,
        ),
      },
    );
    await _pump(tester, link, allHosts: false);

    for (final i in [1, 2, 3, 4, 5, 7]) {
      expect(_inSidebar(find.text('Root $i')), findsOneWidget, reason: '$i');
    }
    expect(_inSidebar(find.text('Root 6')), findsNothing);
    expect(_inSidebar(find.text('Running Child')), findsOneWidget);
    expect(_top(tester, 'Root 7'), lessThan(_top(tester, 'Running Child')));
    expect(_left(tester, 'Running Child') - _left(tester, 'Root 7'), 36.0);
    expect(_inSidebar(find.text('Show more (1)')), findsOneWidget);
  });

  LinkState foldState(LinkedDesktop host) => LinkState(
    device: host.device,
    projects: const [
      ProjectInfo(id: _projectPath, name: 'Alpha', path: _projectPath),
    ],
    sessions: [
      _session(
        'parent',
        project: _projectPath,
        title: 'Parent',
        updatedAt: base,
      ),
      _session(
        'kid-a',
        project: _projectPath,
        title: 'Kid A',
        updatedAt: base.subtract(const Duration(minutes: 1)),
        parentId: 'parent',
        asideOrder: 0,
        status: LinkSessionStatus.needsInput,
      ),
      _session(
        'kid-b',
        project: _projectPath,
        title: 'Kid B',
        updatedAt: base.subtract(const Duration(minutes: 2)),
        parentId: 'parent',
        asideOrder: 1,
      ),
    ],
  );

  for (final merged in [true, false]) {
    testWidgets('${merged ? 'merged' : 'host'} view lists a conversation\'s '
        'five most recent children, the rest on asking', (tester) async {
      final host = _host('host-a', 'Studio');
      final link = _FakeDesktopLink(
        hostList: [host],
        filtered: merged ? null : host,
        active: host,
        states: {
          host.id: LinkState(
            device: host.device,
            projects: const [
              ProjectInfo(id: _projectPath, name: 'Alpha', path: _projectPath),
            ],
            sessions: [
              _session(
                'parent',
                project: _projectPath,
                title: 'Parent',
                updatedAt: base,
              ),
              for (var i = 1; i <= 9; i++)
                _session(
                  'kid-$i',
                  project: _projectPath,
                  title: 'Kid $i',
                  updatedAt: base.subtract(Duration(minutes: i)),
                  parentId: 'parent',
                  asideOrder: 9 - i,
                  status: i == 8
                      ? LinkSessionStatus.running
                      : LinkSessionStatus.idle,
                ),
              _session(
                'other',
                project: _projectPath,
                title: 'Other',
                updatedAt: base.subtract(const Duration(hours: 1)),
              ),
            ],
          ),
        },
      );
      final workspace = await _pump(tester, link, allHosts: merged);
      final group = Workspace.linkedAsidesGroup('host-a', 'parent');
      List<String> listed() => [
        for (final text in tester.widgetList<Text>(
          _inSidebar(find.textContaining(RegExp('^(Kid|Other|Show)'))),
        ))
          text.data!,
      ]..sort((a, b) => _top(tester, a).compareTo(_top(tester, b)));

      // The one at work too, past the five.
      const recent = ['Kid 1', 'Kid 2', 'Kid 3', 'Kid 4', 'Kid 5'];
      expect(listed(), [...recent, 'Show more (3)', 'Kid 8', 'Other']);
      expect(
        _left(tester, 'Show more (3)'),
        greaterThan(_left(tester, 'Parent')),
      );

      final toggle = _top(tester, 'Show more (3)');
      await tester.tap(_inSidebar(find.text('Show more (3)')));
      await tester.pump();
      expect(workspace.isExpanded(group), isTrue);
      expect(listed(), [
        ...recent,
        'Show less',
        for (var i = 6; i <= 9; i++) 'Kid $i',
        'Other',
      ]);
      expect(_top(tester, 'Show less'), toggle);

      await tester.tap(_inSidebar(find.text('Show less')));
      await tester.pump();
      expect(listed(), [...recent, 'Show more (3)', 'Kid 8', 'Other']);

      // The open one too.
      link.show('kid-7');
      await tester.pump();
      expect(listed(), [...recent, 'Show more (2)', 'Kid 7', 'Kid 8', 'Other']);

      // Folded, no toggle.
      workspace.toggleCollapsed(group);
      await tester.pump();
      expect(listed(), ['Kid 7', 'Other']);

      if (merged) return;
      // Searching, every match is listed.
      await tester.tap(_inSidebar(find.bySemanticsLabel('Search')));
      await tester.pump();
      await tester.enterText(_inSidebar(find.byType(TextField)), 'Alp');
      await tester.pump();
      expect(listed(), [for (var i = 1; i <= 9; i++) 'Kid $i', 'Other']);
    });
  }

  testWidgets('linked conversations folded or expanded by an earlier '
      'version stay so', (tester) async {
    final host = _host('host-a', 'Studio');
    final sessions = [
      for (final parent in ['shut', 'full']) ...[
        _session(
          parent,
          project: _projectPath,
          title: 'Parent $parent',
          updatedAt: base,
        ),
        for (var i = 1; i <= 6; i++)
          _session(
            '$parent-$i',
            project: _projectPath,
            title: 'Kid $parent $i',
            updatedAt: base.subtract(Duration(minutes: i)),
            parentId: parent,
          ),
      ],
    ];
    final link = _FakeDesktopLink(
      hostList: [host],
      states: {
        host.id: LinkState(
          device: host.device,
          projects: const [
            ProjectInfo(id: _projectPath, name: 'Alpha', path: _projectPath),
          ],
          sessions: sessions,
        ),
      },
    );
    final workspace = await _pump(
      tester,
      link,
      preferences: MemoryPreferenceStore({
        'sidebar': {
          'foldedLinkedAsides': ['["host-a","shut"]'],
          'expanded': ['linkedAsides:["host-a","full"]'],
        },
      }),
    );
    expect(
      workspace.isCollapsed(Workspace.linkedAsidesGroup('host-a', 'shut')),
      isTrue,
    );
    expect(_inSidebar(find.textContaining('Kid shut')), findsNothing);
    expect(
      workspace.isExpanded(Workspace.linkedAsidesGroup('host-a', 'full')),
      isTrue,
    );
    expect(_inSidebar(find.text('Kid full 6')), findsOneWidget);
  });

  testWidgets('host view expands a long project, then folds it back', (
    tester,
  ) async {
    final host = _host('host-a', 'Studio');
    final link = _FakeDesktopLink(
      hostList: [host],
      filtered: host,
      active: host,
      states: {
        host.id: LinkState(
          device: host.device,
          projects: const [
            ProjectInfo(id: _projectPath, name: 'Alpha', path: _projectPath),
          ],
          sessions: [
            for (var i = 1; i <= 7; i++)
              _session(
                'root-$i',
                project: _projectPath,
                title: 'Root $i',
                updatedAt: base.subtract(Duration(minutes: i)),
              ),
          ],
        ),
      },
    );
    await _pump(tester, link, allHosts: false);
    expect(_inSidebar(find.text('Root 6')), findsNothing);
    await tester.tap(_inSidebar(find.text('Show more (2)')));
    await tester.pump();
    expect(_inSidebar(find.text('Root 7')), findsOneWidget);
    await tester.tap(_inSidebar(find.text('Show less')));
    await tester.pump();
    expect(_inSidebar(find.text('Root 7')), findsNothing);
    expect(_inSidebar(find.text('Show more (2)')), findsOneWidget);
  });

  ThreadStatus statusLeftOf(WidgetTester tester, String title) {
    final row = find.ancestor(
      of: _inSidebar(find.text(title)),
      matching: find.byType(GiveWayRow),
    );
    return tester
        .widget<StatusIndicator>(
          find.descendant(
            of: row.first,
            matching: find.byType(StatusIndicator),
          ),
        )
        .status;
  }

  testWidgets('merged view folds a linked conversation\'s children, keeping '
      'the open one and telling their status on the parent', (tester) async {
    final host = _host('host-a', 'Studio');
    final link = _FakeDesktopLink(
      hostList: [host],
      active: host,
      states: {host.id: foldState(host)},
    );
    final workspace = await _pump(tester, link);
    expect(_inSidebar(find.text('Kid A')), findsOneWidget);
    expect(_inSidebar(find.text('Kid B')), findsOneWidget);
    expect(statusLeftOf(tester, 'Parent'), ThreadStatus.idle);

    // Hovered, the parent's status gives way to the arrow that folds.
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: tester.getCenter(find.text('Parent')));
    await tester.pump();
    final arrow = _inSidebar(find.byIcon(Icons.chevron_right_rounded));
    expect(arrow, findsOneWidget);
    await tester.tap(arrow);
    await tester.pump();
    await mouse.moveTo(Offset.zero);
    await tester.pump();

    expect(workspace.isCollapsed('linkedAsides:host-a:parent'), isTrue);
    expect(_inSidebar(find.text('Kid A')), findsNothing);
    expect(_inSidebar(find.text('Kid B')), findsNothing);
    expect(_inSidebar(find.text('2')), findsOneWidget);
    expect(statusLeftOf(tester, 'Parent'), ThreadStatus.needsInput);

    // The one open stays listed under it, folded.
    link.show('kid-b');
    await tester.pump();
    expect(_inSidebar(find.text('Kid A')), findsNothing);
    expect(_inSidebar(find.text('Kid B')), findsOneWidget);

    // The tag unfolds them.
    await tester.tap(_inSidebar(find.text('2')));
    await tester.pump();
    expect(workspace.isCollapsed('linkedAsides:host-a:parent'), isFalse);
    expect(_inSidebar(find.text('Kid A')), findsOneWidget);
    expect(_inSidebar(find.text('2')), findsNothing);
  });

  testWidgets('host view folds a conversation\'s children; a search lists '
      'every match', (tester) async {
    final host = _host('host-a', 'Studio');
    final link = _FakeDesktopLink(
      hostList: [host],
      filtered: host,
      active: host,
      states: {host.id: foldState(host)},
    );
    final workspace = await _pump(tester, link, allHosts: false);
    expect(_inSidebar(find.text('Kid A')), findsOneWidget);

    workspace.toggleCollapsed('linkedAsides:host-a:parent');
    await tester.pump();
    expect(_inSidebar(find.text('Kid A')), findsNothing);
    expect(_inSidebar(find.text('Kid B')), findsNothing);
    expect(_inSidebar(find.text('2')), findsOneWidget);
    expect(statusLeftOf(tester, 'Parent'), ThreadStatus.needsInput);
    // Another host's conversation of the same id folds apart.
    expect(workspace.isCollapsed('linkedAsides:host-b:parent'), isFalse);

    await tester.tap(_inSidebar(find.bySemanticsLabel('Search')));
    await tester.pump();
    // The project's name matches them all, nested as they are.
    await tester.enterText(_inSidebar(find.byType(TextField)), 'Alp');
    await tester.pump();
    expect(_inSidebar(find.text('Kid A')), findsOneWidget);
    expect(_inSidebar(find.text('Kid B')), findsOneWidget);
    expect(_left(tester, 'Kid A') - _left(tester, 'Parent'), 36.0);
    expect(_inSidebar(find.text('2')), findsNothing);
  });
}
