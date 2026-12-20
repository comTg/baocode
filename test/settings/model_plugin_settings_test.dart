import 'dart:async';
import 'dart:io';

import 'package:baocode/ide/ide_button.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:baocode/models/plugins/plugin_settings.dart';
import 'package:baocode/models/secret_store.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/settings/pages/model_plugin_settings.dart';
import 'package:baocode/settings/pages/models_page.dart';
import 'package:baocode/settings/pages/settings_dropdown.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:baocode/workspace/workspace.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _package = '@magpie-community/opencode-qoder-auth';

class _FakePluginService implements PluginSettingsService {
  _FakePluginService({
    this.state = const PluginPackageState(
      current: null,
      latestApproved: '1.2.3',
      locked: null,
      previous: null,
    ),
    this.supported = true,
    this.isolator = true,
    this.nodeCheck = const PluginNodeCheck.available(
      source: PluginNodeSource.managed,
      executable: r'C:\managed\node.exe',
      version: '24.24.0',
    ),
  });

  bool supported;
  bool isolator;
  PluginPackageState state;
  PluginNodeCheck nodeCheck;

  int statusFailures = 0;
  Object statusError = const PluginSettingsException(
    PluginSettingsFailure.ioFailed,
  );
  int isolatorCalls = 0;
  int statusCalls = 0;
  int checkNodeCalls = 0;
  int prepareCalls = 0;
  int installCalls = 0;
  int updateCalls = 0;
  int rollbackCalls = 0;
  int checkInstalledCalls = 0;
  int setLockCalls = 0;

  final List<NodeRuntimeSettings> nodeChecks = [];
  final List<List<String>> checkedProjects = [];
  final List<NodeRuntimeSettings> installedWith = [];
  final List<bool> installAllowDownload = [];
  final List<String> installVersions = [];
  final List<bool> updateAllowDownload = [];
  final List<bool> rollbackAllowDownload = [];
  final List<bool> checkAllowDownload = [];
  final List<String?> locks = [];

  Future<PluginNodeCheck> Function(
    NodeRuntimeSettings node,
    List<String> projectDirectories,
  )?
  checkNodeHandler;

  Future<void> Function(
    void Function(double)? onProgress,
    Future<void>? cancel,
  )?
  prepareHandler;

  Future<PluginPackageState> Function(
    String version,
    NodeRuntimeSettings node,
    List<String> projectDirectories,
    bool allowManagedNodeDownload,
    void Function(double)? onProgress,
    Future<void>? cancel,
  )?
  installHandler;

  Future<PluginPackageState> Function(
    NodeRuntimeSettings node,
    List<String> projectDirectories,
    bool allowManagedNodeDownload,
    void Function(double)? onProgress,
    Future<void>? cancel,
  )?
  updateHandler;

  Future<PluginPackageState> Function(
    NodeRuntimeSettings node,
    List<String> projectDirectories,
    bool allowManagedNodeDownload,
    Future<void>? cancel,
  )?
  rollbackHandler;

  Future<PluginPackageState> Function(
    NodeRuntimeSettings node,
    List<String> projectDirectories,
    bool allowManagedNodeDownload,
    Future<void>? cancel,
  )?
  checkInstalledHandler;

  Future<PluginPackageState> Function(String? version)? setLockHandler;
  bool cancelCompleted = false;

  @override
  bool get isolationSupported => supported;

  @override
  Future<bool> isolatorAvailable() async {
    isolatorCalls++;
    return isolator;
  }

  @override
  Future<PluginPackageState> status() async {
    statusCalls++;
    if (statusFailures > 0) {
      statusFailures--;
      throw statusError;
    }
    return state;
  }

  @override
  Future<PluginNodeCheck> checkNode({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
  }) async {
    checkNodeCalls++;
    nodeChecks.add(node);
    checkedProjects.add([...projectDirectories]);
    final handler = checkNodeHandler;
    if (handler != null) return handler(node, projectDirectories);
    return nodeCheck;
  }

  @override
  Future<void> prepareManagedNode({
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    prepareCalls++;
    if (cancel != null) {
      unawaited(cancel.whenComplete(() => cancelCompleted = true));
    }
    final handler = prepareHandler;
    if (handler != null) {
      await handler(onProgress, cancel);
      return;
    }
    onProgress?.call(1);
  }

  @override
  Future<PluginPackageState> install(
    String version, {
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    installCalls++;
    installVersions.add(version);
    installedWith.add(node);
    installAllowDownload.add(allowManagedNodeDownload);
    if (cancel != null) {
      unawaited(cancel.whenComplete(() => cancelCompleted = true));
    }
    final handler = installHandler;
    if (handler != null) {
      state = await handler(
        version,
        node,
        projectDirectories,
        allowManagedNodeDownload,
        onProgress,
        cancel,
      );
      return state;
    }
    state = PluginPackageState(
      current: version,
      latestApproved: state.latestApproved,
      locked: state.locked,
      previous: state.current ?? state.previous,
    );
    return state;
  }

  @override
  Future<PluginPackageState> update({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    void Function(double progress)? onProgress,
    Future<void>? cancel,
  }) async {
    updateCalls++;
    installedWith.add(node);
    updateAllowDownload.add(allowManagedNodeDownload);
    final handler = updateHandler;
    if (handler != null) {
      state = await handler(
        node,
        projectDirectories,
        allowManagedNodeDownload,
        onProgress,
        cancel,
      );
      return state;
    }
    state = PluginPackageState(
      current: state.latestApproved,
      latestApproved: state.latestApproved,
      locked: state.locked,
      previous: state.current ?? state.previous,
    );
    return state;
  }

  @override
  Future<PluginPackageState> rollback({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    Future<void>? cancel,
  }) async {
    rollbackCalls++;
    installedWith.add(node);
    rollbackAllowDownload.add(allowManagedNodeDownload);
    final handler = rollbackHandler;
    if (handler != null) {
      state = await handler(
        node,
        projectDirectories,
        allowManagedNodeDownload,
        cancel,
      );
      return state;
    }
    final target = state.previous;
    state = PluginPackageState(
      current: target,
      latestApproved: state.latestApproved,
      locked: state.locked,
      previous: state.current,
    );
    return state;
  }

  @override
  Future<PluginPackageState> checkInstalled({
    required NodeRuntimeSettings node,
    required List<String> projectDirectories,
    required bool allowManagedNodeDownload,
    Future<void>? cancel,
  }) async {
    checkInstalledCalls++;
    installedWith.add(node);
    checkAllowDownload.add(allowManagedNodeDownload);
    final handler = checkInstalledHandler;
    if (handler != null) {
      state = await handler(
        node,
        projectDirectories,
        allowManagedNodeDownload,
        cancel,
      );
      return state;
    }
    return state;
  }

  @override
  Future<PluginPackageState> setLock(String? version) async {
    setLockCalls++;
    locks.add(version);
    final handler = setLockHandler;
    if (handler != null) {
      state = await handler(version);
      return state;
    }
    state = PluginPackageState(
      current: state.current,
      latestApproved: state.latestApproved,
      locked: version,
      previous: state.previous,
    );
    return state;
  }
}

class _SectionHarness extends StatefulWidget {
  const _SectionHarness({
    super.key,
    required this.service,
    this.initialOpen = true,
    this.projectDirectories = const [],
  });

  final PluginSettingsService service;
  final bool initialOpen;
  final List<String> projectDirectories;

  @override
  State<_SectionHarness> createState() => _SectionHarnessState();
}

class _SectionHarnessState extends State<_SectionHarness> {
  late bool _open = widget.initialOpen;

  @override
  Widget build(BuildContext context) => MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: ModelPluginSettingsSection(
          open: _open,
          onToggle: () => setState(() => _open = !_open),
          service: widget.service,
          projectDirectories: widget.projectDirectories,
        ),
      ),
    ),
  );
}

void main() {
  late Directory data;
  late SettingsFiles files;
  late SettingsFiles previousSettings;

  setUp(() async {
    data = await Directory.systemTemp.createTemp('baocode-plugin-settings-');
    final saved = SettingsFiles.instance;
    previousSettings = saved;
    files = SettingsFiles(DataDirectory(data.path));
    await files.load();
    SettingsFiles.instance = files;
  });

  tearDown(() async {
    SettingsFiles.instance = previousSettings;
    files.dispose();
    await data.delete(recursive: true);
  });

  Future<void> pumpSection(
    WidgetTester tester,
    _FakePluginService service, {
    bool open = true,
    List<String> projectDirectories = const [],
  }) async {
    tester.view.physicalSize = const Size(1000, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _SectionHarness(
        service: service,
        initialOpen: open,
        projectDirectories: projectDirectories,
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> settle(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 100; i++) {
      if (done()) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    fail('timed out');
  }

  Future<void> submitPath(
    WidgetTester tester,
    String value, {
    bool Function()? until,
  }) async {
    final field = find.byType(TextField);
    await tester.tap(field);
    await tester.enterText(field, value);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    if (until != null) await settle(tester, until);
    await tester.pump();
  }

  Future<void> chooseMode(
    WidgetTester tester,
    String label, {
    required bool Function() until,
  }) async {
    await tester.tap(find.byType(SettingsDropdown));
    await tester.pumpAndSettle();
    await tester.tap(find.text(label).last);
    await tester.pump();
    await settle(tester, until);
    await tester.pump();
  }

  void expectNoPluginRuns(_FakePluginService service) {
    expect(service.prepareCalls, 0);
    expect(service.installCalls, 0);
    expect(service.updateCalls, 0);
    expect(service.rollbackCalls, 0);
    expect(service.checkInstalledCalls, 0);
  }

  void expectNoPluginActions(_FakePluginService service) {
    expectNoPluginRuns(service);
    expect(service.setLockCalls, 0);
  }

  testWidgets('desktop entry is folded, lazy and passes only local projects', (
    tester,
  ) async {
    final service = _FakePluginService();
    final providers = ModelProviders.memory(secrets: MemorySecretStore());
    const localPath = r'C:\work\local';
    const remotePath = 'ssh://dev/remote/project';
    final workspace = Workspace(
      projects: const [
        Project('local', localPath),
        Project('remote', remotePath),
      ],
    );
    addTearDown(workspace.dispose);
    tester.view.physicalSize = const Size(1000, 2200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ModelsSettingsPage(
            providers: providers,
            workspace: workspace,
            pluginSettings: service,
            featured: Future.value(const []),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Community Model Plugin'), findsOneWidget);
    expect(
      find.textContaining(
        'Offline check only; sign-in and chat are not available yet.',
      ),
      findsNothing,
    );
    expect(service.isolatorCalls, 0);
    expect(service.statusCalls, 0);
    expect(service.checkNodeCalls, 0);
    expect(service.installCalls, 0);
    expect(service.prepareCalls, 0);

    await tester.tap(find.text('Community Model Plugin'));
    await tester.pumpAndSettle();

    expect(
      find.textContaining(
        'Offline check only; sign-in and chat are not available yet.',
      ),
      findsOneWidget,
    );
    expect(service.isolatorCalls, 1);
    expect(service.statusCalls, 1);
    expect(service.checkNodeCalls, 0);
    expect(service.installCalls, 0);
    expect(service.updateCalls, 0);
    expect(service.rollbackCalls, 0);
    expect(service.checkInstalledCalls, 0);
    expect(service.prepareCalls, 0);
    expect(service.setLockCalls, 0);
    expect(files.settings.values, isEmpty);

    await tester.tap(find.widgetWithText(IdeButton, 'Check Node'));
    await tester.pumpAndSettle();
    expect(service.checkNodeCalls, 1);
    expect(service.checkedProjects.single, [localPath]);
    expect(service.installCalls, 0);
    expect(service.prepareCalls, 0);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('mobile does not show the community plugin entry', (
    tester,
  ) async {
    final service = _FakePluginService();
    final providers = ModelProviders.memory(secrets: MemorySecretStore());
    tester.view.physicalSize = const Size(1000, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ModelsSettingsPage(
            providers: providers,
            pluginSettings: service,
            featured: Future.value(const []),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Community Model Plugin'), findsNothing);
    expect(service.isolatorCalls, 0);
    expect(service.statusCalls, 0);
  });

  testWidgets(
    'macOS explains isolation is unsupported without calling service',
    (tester) async {
      final service = _FakePluginService();
      await pumpSection(tester, service);
      expect(
        find.text(
          'Offline sandboxing is not yet supported on macOS, so this plugin cannot be checked or managed here.',
        ),
        findsOneWidget,
      );
      expect(
        find.textContaining(
          'Offline check only; sign-in and chat are not available yet.',
        ),
        findsOneWidget,
      );
      expect(find.text('Check Node'), findsNothing);
      expect(service.isolatorCalls, 0);
      expect(service.statusCalls, 0);
      expect(service.checkNodeCalls, 0);
      expect(service.installCalls, 0);
      expect(service.prepareCalls, 0);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
  );

  testWidgets('unsupported platform service refuses UI operations', (
    tester,
  ) async {
    final service = _FakePluginService(supported: false);
    await pumpSection(tester, service);
    expect(
      find.text('Offline sandbox checks are not supported on this platform.'),
      findsOneWidget,
    );
    expect(service.isolatorCalls, 0);
    expect(service.statusCalls, 0);
    expectNoPluginActions(service);
    expect(find.text('Check Node'), findsNothing);
  });

  testWidgets('node mode and path persist; custom requires a path', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await files.settings.update(NodeRuntimeSettings.modeKey, 'custom');
      await files.settings.update(
        NodeRuntimeSettings.pathKey,
        r'C:\initial\node.exe',
      );
    });
    final service = _FakePluginService();
    await pumpSection(tester, service);

    expect(find.text('Custom path'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      r'C:\initial\node.exe',
    );

    await submitPath(tester, '   ');
    expect(
      find.text('A Node path is required in custom path mode.'),
      findsOneWidget,
    );
    expect(files.settings[NodeRuntimeSettings.pathKey], r'C:\initial\node.exe');

    await submitPath(
      tester,
      r'  C:\tools\node.exe  ',
      until: () =>
          files.settings[NodeRuntimeSettings.pathKey] == r'C:\tools\node.exe',
    );
    expect(files.settings[NodeRuntimeSettings.pathKey], r'C:\tools\node.exe');
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      r'C:\tools\node.exe',
    );

    await chooseMode(
      tester,
      'System only',
      until: () => files.settings[NodeRuntimeSettings.modeKey] == 'system',
    );
    expect(files.settings[NodeRuntimeSettings.modeKey], 'system');
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Prepare managed Node'), findsNothing);
    expect(files.settings[NodeRuntimeSettings.pathKey], r'C:\tools\node.exe');

    await chooseMode(
      tester,
      'Auto',
      until: () => files.settings[NodeRuntimeSettings.modeKey] == 'auto',
    );
    expect(files.settings[NodeRuntimeSettings.modeKey], 'auto');
    expect(find.text('Preferred path (optional)'), findsOneWidget);
    expect(find.text('Clear'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      r'C:\tools\node.exe',
    );

    await tester.tap(find.text('Clear'));
    await tester.pump();
    await settle(
      tester,
      () => files.settings[NodeRuntimeSettings.pathKey] == null,
    );
    await tester.pump();
    expect(files.settings[NodeRuntimeSettings.pathKey], isNull);
    expect(find.text('Clear'), findsNothing);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );

    await chooseMode(
      tester,
      'Managed only',
      until: () => files.settings[NodeRuntimeSettings.modeKey] == 'managed',
    );
    expect(files.settings[NodeRuntimeSettings.modeKey], 'managed');
    expect(find.byType(TextField), findsNothing);
    expect(find.text('Prepare managed Node'), findsOneWidget);
  });

  testWidgets('node preference save failure rolls back and reports locally', (
    tester,
  ) async {
    final service = _FakePluginService();
    await pumpSection(tester, service);
    Directory(File(files.settings.path).parent.path)
        .createSync(recursive: true);
    File(files.settings.path).writeAsStringSync('{ not valid json');
    await chooseMode(
      tester,
      'System only',
      until: () =>
          find.text('Could not save Node settings.').evaluate().isNotEmpty,
    );
    expect(find.text('Could not save Node settings.'), findsOneWidget);
    expect(find.text('Auto'), findsOneWidget);
    expect(files.settings[NodeRuntimeSettings.modeKey], isNull);
  });

  testWidgets(
    'node check is local-only, shows diagnostics and invalidates stale results',
    (tester) async {
      final pending = Completer<PluginNodeCheck>();
      final service = _FakePluginService(
        nodeCheck: const PluginNodeCheck.unavailable(
          issues: [
            PluginNodeIssue(PluginNodeIssueKind.notFound),
            PluginNodeIssue(PluginNodeIssueKind.needsDownload),
          ],
          needsInstall: true,
        ),
      );
      service.checkNodeHandler = (node, dirs) => pending.future;
      await pumpSection(
        tester,
        service,
        projectDirectories: const ['/work/local'],
      );

      await tester.tap(find.widgetWithText(IdeButton, 'Check Node'));
      await tester.pump();
      expect(find.text('Checking Node…'), findsOneWidget);
      expect(service.checkNodeCalls, 1);
      expect(service.nodeChecks.single.mode, NodeMode.auto);

      await chooseMode(
        tester,
        'System only',
        until: () => files.settings[NodeRuntimeSettings.modeKey] == 'system',
      );
      expect(find.text('Checking Node…'), findsNothing);
      pending.complete(
        const PluginNodeCheck.available(
          source: PluginNodeSource.system,
          executable: '/usr/bin/node',
          version: '24.24.0',
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Node available'), findsNothing);
      expect(service.installCalls, 0);
      expect(service.prepareCalls, 0);
      expect(service.updateCalls, 0);

      service.checkNodeHandler = null;
      service.nodeCheck = const PluginNodeCheck.available(
        source: PluginNodeSource.preferred,
        executable: r'C:\node\node.exe',
        version: '24.24.0',
      );
      await tester.tap(find.widgetWithText(IdeButton, 'Check Node'));
      await tester.pumpAndSettle();
      expect(find.text('Node available'), findsOneWidget);
      expect(find.text('Source: Preferred path'), findsOneWidget);
      expect(find.text('Version: 24.24.0'), findsOneWidget);
      expect(find.text(r'Path: C:\node\node.exe'), findsOneWidget);
      expect(
        find.text(
          'Only a verified Node 24.24.0 is supported. Auto prefers a trusted system version.',
        ),
        findsOneWidget,
      );
      expect(find.text('Check result'), findsOneWidget);

      await chooseMode(
        tester,
        'Managed only',
        until: () => files.settings[NodeRuntimeSettings.modeKey] == 'managed',
      );
      expect(find.text('Node available'), findsNothing);
      expect(find.text('Prepare managed Node'), findsOneWidget);
    },
  );

  testWidgets('node check failures are readable and never execute anything', (
    tester,
  ) async {
    final service = _FakePluginService();
    service.checkNodeHandler = (node, dirs) async =>
        const PluginNodeCheck.unavailable(
          issues: [
            PluginNodeIssue(PluginNodeIssueKind.untrusted),
            PluginNodeIssue(PluginNodeIssueKind.untrusted),
            PluginNodeIssue(PluginNodeIssueKind.needsDownload),
          ],
          needsInstall: true,
        );
    await pumpSection(tester, service);
    await tester.tap(find.widgetWithText(IdeButton, 'Check Node'));
    await tester.pumpAndSettle();
    expect(find.text('No usable Node 24.24.0 was found.'), findsOneWidget);
    expect(
      find.text('• The file did not pass the pinned trust check.'),
      findsOneWidget,
    );
    expect(
      find.text('• Managed Node 24.24.0 needs to be prepared.'),
      findsOneWidget,
    );
    expect(service.installCalls, 0);
    expect(service.prepareCalls, 0);
  });

  testWidgets(
    'plugin actions confirm package, sandbox and downloads; cancel has no side effects',
    (tester) async {
      final service = _FakePluginService();
      await pumpSection(tester, service);

      expect(find.text('Qoder / Qoder CN'), findsOneWidget);
      expect(find.text('Not installed'), findsOneWidget);
      expect(find.textContaining('1.2.3'), findsWidgets);
      expect(find.text('Install 1.2.3'), findsOneWidget);
      expect(find.text('Latest approved version'), findsNothing);
      expect(find.text('Previous version'), findsNothing);
      expect(find.text('Plugin actions'), findsNothing);
      expect(find.text('Check installed version'), findsNothing);
      expect(find.text('Lock current version'), findsNothing);

      await tester.tap(find.text('Install 1.2.3'));
      await tester.pumpAndSettle();
      expect(find.text('Install community model plugin?'), findsOneWidget);
      expect(find.textContaining(_package), findsOneWidget);
      expect(find.textContaining('1.2.3'), findsWidgets);
      expect(find.textContaining('110 KB'), findsOneWidget);
      expect(find.textContaining('34–59 MB'), findsNothing);
      expect(
        find.textContaining('No account will be signed in or authorized.'),
        findsOneWidget,
      );
      expect(service.checkNodeCalls, 1);
      expect(service.nodeChecks.single.mode, NodeMode.auto);
      expectNoPluginActions(service);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Install community model plugin?'), findsNothing);
      expectNoPluginActions(service);
      expect(find.text('Not installed'), findsOneWidget);

      await tester.tap(find.text('Install 1.2.3'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      expect(service.installCalls, 1);
      expect(service.installVersions.single, '1.2.3');
      expect(service.installAllowDownload.single, isFalse);
      expect(find.text('Offline preflight passed.'), findsOneWidget);
      expect(find.text('1.2.3'), findsWidgets);
      expect(find.text('Not installed'), findsNothing);
      expect(find.text('Lock current version'), findsOneWidget);
      expect(find.text('Check installed version'), findsOneWidget);
      expect(find.text('Update to 1.2.3'), findsNothing);
      expect(find.textContaining('Roll back to'), findsNothing);
    },
  );

  testWidgets(
    'managed Node download is confirmed only when needed and allowed',
    (tester) async {
      final service = _FakePluginService(
        nodeCheck: const PluginNodeCheck.unavailable(
          issues: [PluginNodeIssue(PluginNodeIssueKind.needsDownload)],
          needsInstall: true,
        ),
      );
      await pumpSection(tester, service);

      await tester.tap(find.text('Install 1.2.3'));
      await tester.pumpAndSettle();
      expect(find.text('Install community model plugin?'), findsOneWidget);
      expect(find.textContaining('110 KB'), findsOneWidget);
      expect(find.textContaining('34–59 MB'), findsOneWidget);
      expect(find.textContaining('Nothing will be downloaded.'), findsNothing);
      expectNoPluginActions(service);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expectNoPluginActions(service);

      await tester.tap(find.text('Install 1.2.3'));
      await tester.pumpAndSettle();
      expectNoPluginActions(service);
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      expect(service.installCalls, 1);
      expect(service.installAllowDownload.single, isTrue);
      expect(service.installVersions.single, '1.2.3');
    },
  );

  testWidgets(
    'check confirmation lists only the Node download when needed and cancel has no side effects',
    (tester) async {
      final service = _FakePluginService(
        state: const PluginPackageState(
          current: '1.0.0',
          latestApproved: '1.0.0',
          locked: null,
          previous: null,
        ),
        nodeCheck: const PluginNodeCheck.unavailable(
          issues: [PluginNodeIssue(PluginNodeIssueKind.needsDownload)],
          needsInstall: true,
        ),
      );
      await pumpSection(tester, service);

      await tester.tap(find.text('Check installed version'));
      await tester.pumpAndSettle();
      expect(
        find.text('Check installed community model plugin?'),
        findsOneWidget,
      );
      expect(find.textContaining('34–59 MB'), findsOneWidget);
      expect(
        find.textContaining('Downloads managed Node 24.24.0'),
        findsOneWidget,
      );
      expect(find.textContaining('110 KB'), findsNothing);
      expect(find.textContaining('Nothing will be downloaded.'), findsNothing);
      expect(service.checkNodeCalls, 1);
      expectNoPluginActions(service);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expectNoPluginActions(service);
      expect(service.checkInstalledCalls, 0);
    },
  );

  testWidgets('system-only mode refuses a missing Node without downloading', (
    tester,
  ) async {
    final service = _FakePluginService(
      nodeCheck: const PluginNodeCheck.unavailable(
        issues: [PluginNodeIssue(PluginNodeIssueKind.notFound)],
        needsInstall: true,
      ),
    );
    await pumpSection(tester, service);
    await chooseMode(
      tester,
      'System only',
      until: () => files.settings[NodeRuntimeSettings.modeKey] == 'system',
    );

    await tester.tap(find.text('Install 1.2.3'));
    await tester.pumpAndSettle();
    expect(find.text('Install community model plugin?'), findsNothing);
    expect(
      find.text(
        'No usable Node 24.24.0 was found; check and prepare Node first.',
      ),
      findsOneWidget,
    );
    expectNoPluginActions(service);
    expect(service.checkNodeCalls, 1);
  });

  testWidgets('custom path mode refuses a missing Node without downloading', (
    tester,
  ) async {
    final service = _FakePluginService(
      nodeCheck: const PluginNodeCheck.unavailable(
        issues: [PluginNodeIssue(PluginNodeIssueKind.notFound)],
        needsInstall: true,
      ),
    );
    await pumpSection(tester, service);
    await chooseMode(
      tester,
      'Custom path',
      until: () => files.settings[NodeRuntimeSettings.modeKey] == 'custom',
    );
    const customPath = r'C:\custom\node.exe';
    await submitPath(
      tester,
      customPath,
      until: () => files.settings[NodeRuntimeSettings.pathKey] == customPath,
    );

    await tester.tap(find.text('Install 1.2.3'));
    await tester.pumpAndSettle();
    expect(find.text('Install community model plugin?'), findsNothing);
    expect(
      find.text(
        'No usable Node 24.24.0 was found; check and prepare Node first.',
      ),
      findsOneWidget,
    );
    expectNoPluginActions(service);
    expect(service.checkNodeCalls, 1);
    expect(service.nodeChecks.single.mode, NodeMode.custom);
    expect(service.nodeChecks.single.path, customPath);
  });

  testWidgets(
    'prepare managed Node requires confirmation and can be cancelled',
    (tester) async {
      final gate = Completer<void>();
      final service = _FakePluginService();
      service.prepareHandler = (onProgress, cancel) async {
        onProgress?.call(0.4);
        await gate.future;
      };
      await pumpSection(tester, service);
      expect(find.text('Prepare managed Node'), findsNothing);
      expect(find.text('Check result'), findsOneWidget);

      await chooseMode(
        tester,
        'Managed only',
        until: () => files.settings[NodeRuntimeSettings.modeKey] == 'managed',
      );
      expect(find.text('Prepare managed Node'), findsOneWidget);

      await tester.tap(find.text('Prepare managed Node'));
      await tester.pumpAndSettle();
      expect(find.text('Prepare managed Node 24.24.0?'), findsOneWidget);
      expect(find.textContaining('34–59 MB'), findsOneWidget);
      expect(
        find.textContaining('no account is signed in or authorized'),
        findsOneWidget,
      );
      expectNoPluginActions(service);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expectNoPluginActions(service);

      await tester.tap(find.text('Prepare managed Node'));
      await tester.pumpAndSettle();
      expectNoPluginActions(service);
      await tester.tap(find.text('Download'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(service.prepareCalls, 1);
      expect(find.text('Preparing managed Node…'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(
        tester
            .widget<IdeButton>(
              find.widgetWithText(IdeButton, 'Prepare managed Node'),
            )
            .onPressed,
        isNull,
      );
      gate.complete();
      await tester.pumpAndSettle();
      expect(
        find.text('Managed Node is prepared; check again.'),
        findsOneWidget,
      );
      expect(find.text('Preparing managed Node…'), findsNothing);
      expect(service.installCalls, 0);
    },
  );

  testWidgets('lock, unlock, update, check and rollback transition state', (
    tester,
  ) async {
    final service = _FakePluginService(
      state: const PluginPackageState(
        current: '1.0.0',
        latestApproved: '1.2.3',
        locked: null,
        previous: '0.9.0',
      ),
    );
    await pumpSection(tester, service);

    expect(find.text('1.0.0'), findsOneWidget);
    expect(find.text('1.2.3'), findsOneWidget);
    expect(find.text('0.9.0'), findsOneWidget);
    expect(find.text('Not locked'), findsOneWidget);
    expect(find.text('Update to 1.2.3'), findsOneWidget);
    expect(find.text('Roll back to 0.9.0'), findsOneWidget);

    await tester.tap(find.text('Lock current version'));
    await tester.pumpAndSettle();
    expect(find.text('Lock plugin version?'), findsOneWidget);
    expect(
      find.textContaining('Records a local version lock only'),
      findsOneWidget,
    );
    expectNoPluginActions(service);
    expect(service.checkNodeCalls, 0);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expectNoPluginActions(service);
    expect(service.checkNodeCalls, 0);

    await tester.tap(find.text('Lock current version'));
    await tester.pumpAndSettle();
    expectNoPluginActions(service);
    await tester.tap(find.text('Lock'));
    await tester.pumpAndSettle();
    expect(service.setLockCalls, 1);
    expectNoPluginRuns(service);
    expect(service.locks.single, '1.0.0');
    expect(find.textContaining('Locked to 1.0.0'), findsOneWidget);
    expect(find.text('Unlock'), findsOneWidget);
    expect(
      tester
          .widget<IdeButton>(find.widgetWithText(IdeButton, 'Update to 1.2.3'))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<IdeButton>(
            find.widgetWithText(IdeButton, 'Roll back to 0.9.0'),
          )
          .onPressed,
      isNull,
    );
    expect(service.checkNodeCalls, 0);
    expect(service.updateCalls, 0);
    expect(service.rollbackCalls, 0);

    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
    expect(find.text('Unlock plugin version?'), findsOneWidget);
    expect(
      find.textContaining('Clears the local version lock only'),
      findsOneWidget,
    );
    await tester.tap(find.text('Unlock').last);
    await tester.pumpAndSettle();
    expect(service.setLockCalls, 2);
    expect(service.locks.last, isNull);
    expect(find.text('Not locked'), findsOneWidget);

    await tester.tap(find.text('Update to 1.2.3'));
    await tester.pumpAndSettle();
    expect(find.text('Update community model plugin?'), findsOneWidget);
    expect(find.textContaining(_package), findsOneWidget);
    expect(find.textContaining('110 KB'), findsOneWidget);
    expectNoPluginRuns(service);
    await tester.tap(find.text('Update'));
    await tester.pumpAndSettle();
    expect(service.updateCalls, 1);
    expect(service.updateAllowDownload.single, isFalse);
    expect(find.text('Offline preflight passed.'), findsOneWidget);
    expect(find.text('1.2.3'), findsWidgets);
    expect(find.text('Update to 1.2.3'), findsNothing);
    expect(service.updateCalls, 1);
    expect(find.text('Roll back to 1.0.0'), findsOneWidget);

    await tester.tap(find.text('Check installed version'));
    await tester.pumpAndSettle();
    expect(
      find.text('Check installed community model plugin?'),
      findsOneWidget,
    );
    expect(find.textContaining('Nothing will be downloaded.'), findsOneWidget);
    expect(service.checkInstalledCalls, 0);
    await tester.tap(find.text('Run check'));
    await tester.pumpAndSettle();
    expect(service.checkInstalledCalls, 1);
    expect(service.checkAllowDownload.single, isFalse);
    expect(find.text('Offline preflight passed.'), findsOneWidget);

    await tester.tap(find.text('Roll back to 1.0.0'));
    await tester.pumpAndSettle();
    expect(find.text('Roll back community model plugin?'), findsOneWidget);
    expect(find.textContaining('1.0.0'), findsWidgets);
    expect(find.textContaining('Nothing will be downloaded.'), findsOneWidget);
    expect(service.rollbackCalls, 0);
    await tester.tap(find.text('Roll back'));
    await tester.pumpAndSettle();
    expect(service.rollbackCalls, 1);
    expect(service.rollbackAllowDownload.single, isFalse);
    expect(find.text('Offline preflight passed.'), findsOneWidget);
    expect(find.text('Update to 1.2.3'), findsOneWidget);
    expect(find.textContaining('Roll back to'), findsNothing);
  });

  testWidgets(
    'missing Linux bubblewrap disables plugin runs but local lock still works',
    (tester) async {
      final service = _FakePluginService(
        isolator: false,
        state: const PluginPackageState(
          current: '1.0.0',
          latestApproved: '1.2.3',
          locked: null,
          previous: null,
        ),
      );
      await pumpSection(tester, service);
      expect(
        find.text(
          'Offline sandbox unavailable: Linux requires bubblewrap (/usr/bin/bwrap). Install, check, update and rollback are disabled.',
        ),
        findsOneWidget,
      );
      expect(
        tester
            .widget<IdeButton>(
              find.widgetWithText(IdeButton, 'Check installed version'),
            )
            .onPressed,
        isNull,
      );
      expect(
        tester
            .widget<IdeButton>(
              find.widgetWithText(IdeButton, 'Update to 1.2.3'),
            )
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('Check installed version'));
      await tester.pumpAndSettle();
      expectNoPluginActions(service);
      expect(service.checkNodeCalls, 0);

      await tester.tap(find.text('Lock current version'));
      await tester.pumpAndSettle();
      expectNoPluginActions(service);
      await tester.tap(find.text('Lock'));
      await tester.pumpAndSettle();
      expect(service.setLockCalls, 1);
      expectNoPluginRuns(service);
      expect(service.checkNodeCalls, 0);
      expect(find.textContaining('Locked to 1.0.0'), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'missing sandbox on Windows shows generic guidance without bubblewrap',
    (tester) async {
      final service = _FakePluginService(isolator: false);
      await pumpSection(tester, service);
      expect(
        find.text(
          'Offline sandbox helper is unavailable; install, check, update and rollback are disabled.',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('bubblewrap'), findsNothing);
      expectNoPluginActions(service);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
  );

  testWidgets('uninstalled status refuses check, update and rollback', (
    tester,
  ) async {
    final service = _FakePluginService();
    await pumpSection(tester, service);
    expect(find.text('Check installed version'), findsNothing);
    expect(find.text('Lock current version'), findsNothing);
    expect(find.text('Update to 1.2.3'), findsNothing);
    expect(find.textContaining('Roll back to'), findsNothing);
  });

  testWidgets(
    'operation errors are localized, retryable and do not leak details',
    (tester) async {
      final service = _FakePluginService();
      service.installHandler =
          (version, node, dirs, allow, onProgress, cancel) async {
            throw StateError('raw-secret-details');
          };
      await pumpSection(tester, service);
      await tester.tap(find.text('Install 1.2.3'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      expect(find.text('The operation failed; try again.'), findsOneWidget);
      expect(find.textContaining('raw-secret-details'), findsNothing);
      expect(find.text('Not installed'), findsOneWidget);
      expect(find.text('Install 1.2.3'), findsOneWidget);

      service.installHandler = null;
      await tester.tap(find.text('Install 1.2.3'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pumpAndSettle();
      expect(service.installCalls, 2);
      expect(find.text('Offline preflight passed.'), findsOneWidget);
      expect(find.text('The operation failed; try again.'), findsNothing);
      expect(find.text('Not installed'), findsNothing);
    },
  );

  testWidgets('status load failure is localized and retryable', (tester) async {
    final service = _FakePluginService();
    service
      ..statusFailures = 1
      ..statusError = StateError('secret-status-detail');
    await pumpSection(tester, service);
    expect(find.text('Could not read local plugin state.'), findsOneWidget);
    expect(find.textContaining('secret-status-detail'), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.widgetWithText(IdeButton, 'Check Node'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(service.statusCalls, 2);
    expect(find.text('Not installed'), findsOneWidget);
    expect(find.text('Could not read local plugin state.'), findsNothing);
  });

  testWidgets(
    'install progress never moves backward and cancellation shows no success',
    (tester) async {
      final service = _FakePluginService();
      service.installHandler =
          (version, node, dirs, allow, onProgress, cancel) async {
            onProgress?.call(0.7);
            onProgress?.call(0.25);
            await cancel;
            throw const PluginSettingsException(
              PluginSettingsFailure.cancelled,
            );
          };
      await pumpSection(tester, service);
      await tester.tap(find.text('Install 1.2.3'));
      await tester.pumpAndSettle();
      expectNoPluginActions(service);
      await tester.tap(find.text('Install'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Installing plugin…'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        0.7,
      );
      expect(
        tester
            .widget<IdeButton>(find.widgetWithText(IdeButton, 'Install 1.2.3'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(service.cancelCompleted, isTrue);
      expect(
        find.text('Cancelled. Check the current status before retrying.'),
        findsOneWidget,
      );
      expect(find.textContaining('without changes'), findsNothing);
      expect(find.text('Installing plugin…'), findsNothing);
      expect(find.text('Not installed'), findsOneWidget);
      expect(find.text('Offline preflight passed.'), findsNothing);
    },
  );

  testWidgets(
    'cancelling during non-interruptible check preflight does not report success',
    (tester) async {
      final gate = Completer<void>();
      final service = _FakePluginService(
        state: const PluginPackageState(
          current: '1.0.0',
          latestApproved: '1.2.3',
          locked: null,
          previous: null,
        ),
      );
      Future<void>? receivedCancel;
      service.checkInstalledHandler = (node, dirs, allow, cancel) async {
        receivedCancel = cancel;
        await gate.future;
        return service.state;
      };
      await pumpSection(tester, service);

      await tester.tap(find.text('Check installed version'));
      await tester.pumpAndSettle();
      expect(
        find.text('Check installed community model plugin?'),
        findsOneWidget,
      );
      expectNoPluginActions(service);
      await tester.tap(find.text('Run check'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(service.checkInstalledCalls, 1);
      expect(receivedCancel, isNotNull);
      expect(find.text('Running offline preflight…'), findsOneWidget);
      expect(find.text('Cancel'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();
      expect(
        find.text('Cancelled. Check the current status before retrying.'),
        findsOneWidget,
      );
      expect(find.text('Offline preflight passed.'), findsNothing);
      expect(find.text('1.0.0'), findsOneWidget);
      expect(find.text('Running offline preflight…'), findsNothing);
    },
  );

  testWidgets(
    'disposing during an operation cancels safely without setState errors',
    (tester) async {
      final service = _FakePluginService();
      service.installHandler =
          (version, node, dirs, allow, onProgress, cancel) async {
            onProgress?.call(0.2);
            await cancel;
            return const PluginPackageState(
              current: '1.2.3',
              latestApproved: '1.2.3',
              locked: null,
              previous: null,
            );
          };
      await pumpSection(tester, service);
      await tester.tap(find.text('Install 1.2.3'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Install'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Installing plugin…'), findsOneWidget);

      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await tester.pump();
      await tester.pump();
      expect(service.cancelCompleted, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('narrow layout wraps long paths and status without overflow', (
    tester,
  ) async {
    final service = _FakePluginService(
      state: const PluginPackageState(
        current: '1.0.0+very-long-build-metadata-for-narrow-layout',
        latestApproved: '1.2.3+very-long-build-metadata-for-narrow-layout',
        locked: null,
        previous: '0.9.0+very-long-build-metadata-for-narrow-layout',
      ),
      nodeCheck: const PluginNodeCheck.available(
        source: PluginNodeSource.custom,
        executable: r'C:\a-very-long-folder-name\another-very-long-folder-name\and-more\node.exe',
        version: '24.24.0',
      ),
    );
    tester.view.physicalSize = const Size(320, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _SectionHarness(service: service, initialOpen: true),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(IdeButton, 'Check Node'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Node available'), findsOneWidget);
    expect(
      find.text('Update to 1.2.3+very-long-build-metadata-for-narrow-layout'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('unsubmitted Node path is saved before checking Node', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await files.settings.update(NodeRuntimeSettings.modeKey, 'custom');
      await files.settings.update(
        NodeRuntimeSettings.pathKey,
        r'C:\old\node.exe',
      );
    });
    final service = _FakePluginService();
    await pumpSection(tester, service);

    final field = find.byType(TextField);
    expect(
      tester.widget<TextField>(field).controller!.text,
      r'C:\old\node.exe',
    );
    await tester.tap(field);
    await tester.enterText(field, r'  C:\new\node.exe  ');
    await tester.pump();

    await tester.tap(find.widgetWithText(IdeButton, 'Check Node'));
    await tester.pump();
    await settle(
      tester,
      () =>
          service.checkNodeCalls == 1 &&
          find.text('Node available').evaluate().isNotEmpty,
    );
    expect(files.settings[NodeRuntimeSettings.pathKey], r'C:\new\node.exe');
    expect(service.nodeChecks, hasLength(1));
    expect(service.nodeChecks.single.mode, NodeMode.custom);
    expect(service.nodeChecks.single.path, r'C:\new\node.exe');
    expect(service.installCalls, 0);
    expect(service.prepareCalls, 0);
  });

  testWidgets('unsubmitted Node path is saved before plugin install', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await files.settings.update(NodeRuntimeSettings.modeKey, 'custom');
      await files.settings.update(
        NodeRuntimeSettings.pathKey,
        r'C:\old\node.exe',
      );
    });
    final service = _FakePluginService();
    await pumpSection(tester, service);

    final field = find.byType(TextField);
    await tester.tap(field);
    await tester.enterText(field, r'  C:\install\node.exe  ');
    await tester.pump();

    await tester.tap(find.text('Install 1.2.3'));
    await tester.pump();
    await settle(
      tester,
      () => find.text('Install community model plugin?').evaluate().isNotEmpty,
    );
    expect(files.settings[NodeRuntimeSettings.pathKey], r'C:\install\node.exe');
    expect(service.nodeChecks, hasLength(1));
    expect(service.nodeChecks.single.mode, NodeMode.custom);
    expect(service.nodeChecks.single.path, r'C:\install\node.exe');
    expectNoPluginActions(service);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expectNoPluginActions(service);
  });

  testWidgets(
    'path blur saves input without loss and disables the field while saving',
    (tester) async {
      await tester.runAsync(() async {
        await files.settings.update(NodeRuntimeSettings.modeKey, 'custom');
        await files.settings.update(
          NodeRuntimeSettings.pathKey,
          r'C:\old\node.exe',
        );
      });
      final service = _FakePluginService();
      await pumpSection(tester, service);

      final field = find.byType(TextField);
      await tester.tap(field);
      await tester.enterText(field, r'C:\blur\node.exe');
      await tester.pump();

      await tester.tap(find.text('Node executable path'));
      await tester.pump();
      final pathControl = find.byKey(
        const ValueKey('model-plugin-node-path-field'),
      );
      expect(tester.widget<Opacity>(pathControl).opacity, 0.6);
      expect(
        tester
            .widget<AbsorbPointer>(
              find.descendant(
                of: pathControl,
                matching: find.byType(AbsorbPointer),
              ),
            )
            .absorbing,
        isTrue,
      );
      expect(
        tester
            .widget<ExcludeFocus>(
              find.descendant(
                of: pathControl,
                matching: find.byType(ExcludeFocus),
              ),
            )
            .excluding,
        isTrue,
      );

      await settle(
        tester,
        () =>
            files.settings[NodeRuntimeSettings.pathKey] == r'C:\blur\node.exe',
      );
      await tester.pump();
      expect(
        tester.widget<TextField>(field).controller!.text,
        r'C:\blur\node.exe',
      );
      expect(find.text('Could not save Node settings.'), findsNothing);
      expect(tester.widget<Opacity>(pathControl).opacity, 1);
      expect(
        tester
            .widget<AbsorbPointer>(
              find.descendant(
                of: pathControl,
                matching: find.byType(AbsorbPointer),
              ),
            )
            .absorbing,
        isFalse,
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'path field is disabled during an operation without losing its value',
    (tester) async {
      await tester.runAsync(() async {
        await files.settings.update(
          NodeRuntimeSettings.pathKey,
          r'C:\busy\node.exe',
        );
      });
      final gate = Completer<void>();
      final service = _FakePluginService();
      service.installHandler =
          (version, node, dirs, allow, onProgress, cancel) async {
            await gate.future;
            return const PluginPackageState(
              current: '1.2.3',
              latestApproved: '1.2.3',
              locked: null,
              previous: null,
            );
          };
      await pumpSection(tester, service);

      await tester.tap(find.text('Install 1.2.3'));
      await tester.pumpAndSettle();
      expect(service.nodeChecks.single.path, r'C:\busy\node.exe');
      await tester.tap(find.text('Install'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(service.installCalls, 1);
      expect(find.text('Installing plugin…'), findsOneWidget);

      final pathControl = find.byKey(
        const ValueKey('model-plugin-node-path-field'),
      );
      expect(tester.widget<Opacity>(pathControl).opacity, 0.6);
      expect(
        tester
            .widget<AbsorbPointer>(
              find.descendant(
                of: pathControl,
                matching: find.byType(AbsorbPointer),
              ),
            )
            .absorbing,
        isTrue,
      );
      expect(
        tester
            .widget<ExcludeFocus>(
              find.descendant(
                of: pathControl,
                matching: find.byType(ExcludeFocus),
              ),
            )
            .excluding,
        isTrue,
      );
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        r'C:\busy\node.exe',
      );

      await tester.tap(find.text('Cancel'));
      await tester.pump();
      gate.complete();
      await tester.pumpAndSettle();
      expect(tester.widget<Opacity>(pathControl).opacity, 1);
      expect(
        tester.widget<TextField>(find.byType(TextField)).controller!.text,
        r'C:\busy\node.exe',
      );
    },
  );

  testWidgets(
    'medium and mobile widths wrap long plugin rows without overflow',
    (tester) async {
      final service = _FakePluginService(
        state: const PluginPackageState(
          current: '1.0.0+very-long-build-metadata-for-narrow-layout',
          latestApproved: '1.2.3+very-long-build-metadata-for-narrow-layout',
          locked: null,
          previous: '0.9.0+very-long-build-metadata-for-narrow-layout',
        ),
        nodeCheck: const PluginNodeCheck.available(
          source: PluginNodeSource.custom,
          executable: r'C:\a-very-long-folder-name\another-very-long-folder-name\and-more\node.exe',
          version: '24.24.0',
        ),
      );
      addTearDown(tester.view.reset);
      tester.view.devicePixelRatio = 1;
      for (final width in [320.0, 410.0, 480.0, 520.0, 780.0]) {
        await tester.runAsync(() async {
          await files.settings.update(NodeRuntimeSettings.modeKey, 'auto');
          await files.settings.update(NodeRuntimeSettings.pathKey, null);
        });
        tester.view.physicalSize = Size(width, 2400);
        await tester.pumpWidget(
          _SectionHarness(
            key: ValueKey(width),
            service: service,
            initialOpen: true,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(IdeButton, 'Check Node'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'width $width');

        await tester.tap(find.byType(SettingsDropdown));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Managed only').last);
        await tester.pump();
        await settle(
          tester,
          () => files.settings[NodeRuntimeSettings.modeKey] == 'managed',
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: 'managed width $width');
        expect(find.text('Prepare managed Node'), findsOneWidget);
      }
    },
  );

  testWidgets('a collapsed section does not create the service on open', (
    tester,
  ) async {
    final service = _FakePluginService();
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _SectionHarness(service: service, initialOpen: false),
    );
    await tester.pumpAndSettle();
    expect(find.text('Community Model Plugin'), findsOneWidget);
    expect(find.text('Offline check only'), findsOneWidget);
    expect(service.isolatorCalls, 0);
    expect(service.statusCalls, 0);
    await tester.tap(find.text('Community Model Plugin'));
    await tester.pumpAndSettle();
    expect(service.isolatorCalls, 1);
    expect(service.statusCalls, 1);
  });
}
