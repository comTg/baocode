// Local acceptance test only; both worktrees stay separate. Run from the resolver checkout.
import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:baocode/models/plugins/node_runtime.dart';

import '../../baocode-model-node-installer/lib/models/plugins/managed_node.dart';
import '../../baocode-model-node-installer/lib/models/plugins/node_release.dart';

void main() {
  if (Platform.environment['QA_DOWNLOAD'] == '1') {
    test('official HTTPS via managed downloader, extraction and actual probe', () async {
      final qa = Platform.environment['NODE_QA']!;
      final root = await Directory(qa).createTemp('net-');
      final managed = ManagedNode(root: root.path);
      final digest = NodeRelease.executableSha256For(Abi.current())!;
      var count = 0;
      final resolver = NodeRuntimeResolver(
        settings: {'modelPlugins.nodeMode': 'managed'},
        approvedSha256: {digest},
        allowDownload: true,
        installed: managed.installed,
        install: () => managed.install(onProgress: (_) => count++),
      );
      final result = await resolver.resolve();
      if (result is NodeRuntimeUnavailable) fail(result.reason);
      expect((result as NodeRuntimeFound).version, '24.24.0');
      expect(result.source, NodeRuntimeSource.downloaded);
      expect(count, greaterThan(0));
      print(
        'official source, ${result.version}, progress events: $count, root: ${root.path}',
      );
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
  test(
    'real Linux Node: deny, install, reuse, system first, invalidation',
    () async {
      final qa = Platform.environment['NODE_QA']!;
      final data = await Directory(qa).createTemp('run-');
      final release = NodeRelease.forAbi(Abi.current())!;
      expect(release.platformKey, 'linux-x64');
      var downloads = 0;
      final node = ManagedNode(
        root: data.path,
        downloader: (r, dest, {onProgress, cancel}) async {
          downloads++;
          expect(r.archiveName, 'node-v24.24.0-linux-x64.tar.gz');
          await File('$qa/archive/node.tar.gz').copy(dest.path);
        },
      );
      final approved = {release.executableSha256};
      NodeRuntimeResolver resolve({
        bool permission = false,
        String path = '',
      }) => NodeRuntimeResolver(
        approvedSha256: approved,
        allowDownload: permission,
        environment: {'PATH': path},
        systemDirectories: const [],
        installed: node.installed,
        install: node.install,
      );
      final pending = await resolve().resolve();
      expect(pending, isA<NodeRuntimeUnavailable>());
      expect(downloads, 0);
      final installed = await resolve(permission: true).resolve();
      if (installed is NodeRuntimeUnavailable) fail(installed.reason);
      expect((installed as NodeRuntimeFound).version, '24.24.0');
      expect(installed.source, NodeRuntimeSource.downloaded);
      expect(downloads, 1);
      final cached = await resolve().resolve() as NodeRuntimeFound;
      expect(cached.source, NodeRuntimeSource.managed);
      final system = await data.createTemp('system-');
      final exe = await File(cached.executable).copy('${system.path}/node');
      final existing = resolve(path: system.path);
      final picked = await existing.resolve() as NodeRuntimeFound;
      expect(picked.source, NodeRuntimeSource.system);
      expect(picked.executable, exe.path);
      await exe.rename('${system.path}/node.old');
      final fallback = await existing.resolve() as NodeRuntimeFound;
      expect(fallback.source, NodeRuntimeSource.managed);
      expect(downloads, 1);
      print(
        'real ${cached.version}, downloads: $downloads, data: ${data.path}',
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
