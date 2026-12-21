// End-to-end, temporary data directory only. The offline plugin never has network or a sign-in.
import 'dart:io';
import 'dart:ffi';

import 'package:flutter_test/flutter_test.dart';
import 'package:baocode/models/plugins/linux_plugin_preflight.dart';
import 'package:baocode/models/plugins/linux_plugin_sandbox.dart';
import 'package:baocode/models/plugins/node_runtime.dart';
import 'package:baocode/models/plugins/node_release.dart';
import 'package:baocode/models/plugins/plugin_packages.dart';

void main() {
  test('pinned npm packages: two sites in bwrap, lock, atomic switch, failed preflight, rollback', () async {
    final root = await Directory(Platform.environment['NODE_QA']!)
        .createTemp('pkg-lifecycle-');
    final binary = Platform.environment['BAOCODE_TEST_NODE']!;
    final result = await NodeRuntimeResolver(
      settings: {
        'modelPlugins.nodeMode': 'custom',
        'modelPlugins.nodePath': binary,
      },
      approvedSha256: {NodeRelease.executableSha256For(Abi.current())!},
    ).resolve();
    if (result is NodeRuntimeUnavailable) fail(result.reason);
    final preflight = LinuxPluginPackagePreflight(
      runtime: result as NodeRuntimeFound,
      hostScriptPath: File('assets/model_plugins/host.mjs').absolute.path,
      sandbox: LinuxPluginSandbox.forTesting(
        Platform.environment['BAOCODE_TEST_BWRAP']!,
      ),
    );
    final checks = <String>[];
    final downloads = <String>[];
    bool block = false;
    final manager = PluginPackageManager(
      root: root.path,
      preflight: (req) async {
        if (block) throw StateError('simulated incompatible candidate');
        await preflight.call(req);
        checks.add(req.version);
      },
      downloader: (r, d, {onProgress, cancel}) async {
        downloads.add(r.version);
        if (Platform.environment['QA_LIVE_NPM'] == '1') {
          await downloadPluginPackageArchive(
            r,
            d,
            onProgress: onProgress,
            cancel: cancel,
          );
        } else {
          await File(
            '/mnt/d/code/mygit/baocode-qoder-plugin-poc/artifacts/${r.version}/plugin.tgz',
          ).copy(d.path);
        }
      },
    );
    const v1 = '0.2.108', v2 = '0.2.109';
    expect((await manager.status()).current, isNull);
    await expectLater(
      manager.install(v1),
      throwsA(isA<PluginPackageException>()),
    );
    expect(downloads, isEmpty);
    expect((await manager.install(v1, authorized: true)).current, v1);
    expect((await manager.setLock(v1, authorized: true)).locked, v1);
    final locked = throwsA(
      isA<PluginPackageException>().having(
        (e) => e.failure,
        'reason',
        PluginPackageFailure.locked,
      ),
    );
    await expectLater(manager.update(authorized: true), locked);
    await expectLater(manager.install(v2, authorized: true), locked);
    expect(downloads, [v1]);
    await manager.setLock(null, authorized: true);
    expect((await manager.update(authorized: true)).current, v2);
    await manager.setLock(v2, authorized: true);
    await expectLater(manager.rollback(authorized: true), locked);
    await manager.setLock(null, authorized: true);
    block = true;
    await expectLater(
      manager.rollback(authorized: true),
      throwsA(
        isA<PluginPackageException>().having(
          (e) => e.failure,
          'reason',
          PluginPackageFailure.preflightFailed,
        ),
      ),
    );
    expect((await manager.status()).current, v2);
    block = false;
    expect((await manager.rollback(authorized: true)).current, v1);
    expect((await manager.status()).previous, v2);
    expect(checks, [v1, v2, v1]);
    expect(downloads, [v1, v2]);
    print(
      'both sites preflighted for $checks; downloads $downloads; root ${root.path}',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));
}
