import 'model_plugin_transport.dart'
    show modelPluginEntry, modelPluginPackageName;

/// Internal package id; only catalog versions are used as directory names.
const pluginPackageId = 'qoder';

/// The only package files kept from an approved archive, in extraction order.
const pluginPackageFileNames = [
  'package.json',
  'index.mjs',
  'opencode.mjs',
  'LICENSE-CLIProxyAPI',
];

const pluginPackageEntry = modelPluginEntry;
const pluginPackageMain = './opencode.mjs';
const pluginPackageName = modelPluginPackageName;

final _versionPattern = RegExp(
  r'^(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)$',
);
final _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
final _sha512Pattern = RegExp(r'^[0-9a-f]{128}$');

/// One approved release from the built-in trusted package table.
class PluginPackageRelease {
  const PluginPackageRelease({
    required this.version,
    required this.archiveSha512,
    required this.packageJsonSha256,
    required this.indexMjsSha256,
    required this.opencodeMjsSha256,
    required this.licenseSha256,
  });

  final String version;
  final String archiveSha512;
  final String packageJsonSha256;
  final String indexMjsSha256;
  final String opencodeMjsSha256;
  final String licenseSha256;

  String? sha256For(String fileName) => switch (fileName) {
    'package.json' => packageJsonSha256,
    'index.mjs' => indexMjsSha256,
    'opencode.mjs' => opencodeMjsSha256,
    'LICENSE-CLIProxyAPI' => licenseSha256,
    _ => null,
  };
}

/// The fixed trusted releases of one package. Only these versions and their
/// pinned digests are accepted; there is no remote catalog or signature
/// refresh.
class PluginPackageCatalog {
  PluginPackageCatalog(Iterable<PluginPackageRelease> releases)
    : _releases = Map.unmodifiable(_validated(releases));

  static final builtIn = PluginPackageCatalog(const [
    PluginPackageRelease(
      version: '0.2.108',
      archiveSha512:
          '1ff65e4eecc3f8c7ec15acea72dc5962110c02c3002971e2ae4149c915e17047'
          'e75ce1e45e9d4d687ab3e758167294a6f0909c32956c7253cf35564a1ca7ef08',
      packageJsonSha256:
          'a000a320dcc6e44514590f2e4864685fc7f177989935c2f6b02cdd3d33bb3fc7',
      indexMjsSha256:
          '07cbd95565d6286d24c1472971c00bb67609a4aa9a8b46b5f3ecd40f15eb5aed',
      opencodeMjsSha256:
          '56b757ca6f603867172f1270a3e21f180b5530c56438f522e13400c70b5310cd',
      licenseSha256:
          '879792e89cf1bdd6a8d446033ec87e30496f97dcafc4656dc53f641509b346a6',
    ),
    PluginPackageRelease(
      version: '0.2.109',
      archiveSha512:
          '298f5f30ae85983880f7ac46bf8ec4e4ebd56f05046ee2f4e363d2644a43cef'
          '6309fe17266128b278d61083785fbf26c648e6e2e2d9befd2ce8549b38fe61aaf',
      packageJsonSha256:
          'a7080678f5c9089c9f16a9a1800deea859aa54a9dc4d8402b236a4fcbad1ac9b',
      indexMjsSha256:
          '759d92627e66cd3d2af368e2f238a8d563f536453099a421c9ca9a3e236e6164',
      opencodeMjsSha256:
          '56b757ca6f603867172f1270a3e21f180b5530c56438f522e13400c70b5310cd',
      licenseSha256:
          '879792e89cf1bdd6a8d446033ec87e30496f97dcafc4656dc53f641509b346a6',
    ),
  ]);

  final Map<String, PluginPackageRelease> _releases;

  PluginPackageRelease? release(String version) => _releases[version];

  List<String> get versions => _releases.keys.toList()..sort(_compare);

  String get latestVersion => versions.last;

  static Map<String, PluginPackageRelease> _validated(
    Iterable<PluginPackageRelease> releases,
  ) {
    final result = <String, PluginPackageRelease>{};
    for (final release in releases) {
      if (!_versionPattern.hasMatch(release.version)) {
        throw ArgumentError.value(
          release.version,
          'version',
          'must be major.minor.patch',
        );
      }
      if (!_sha512Pattern.hasMatch(release.archiveSha512)) {
        throw ArgumentError.value(
          release.archiveSha512,
          'archiveSha512',
          'must be lowercase hex SHA-512',
        );
      }
      for (final name in pluginPackageFileNames) {
        final digest = release.sha256For(name);
        if (digest == null || !_sha256Pattern.hasMatch(digest)) {
          throw ArgumentError.value(
            digest,
            '$name sha256',
            'must be lowercase hex SHA-256',
          );
        }
      }
      if (result.containsKey(release.version)) {
        throw ArgumentError.value(
          release.version,
          'version',
          'is listed more than once',
        );
      }
      result[release.version] = release;
    }
    if (result.isEmpty) throw ArgumentError('The catalog has no releases.');
    return result;
  }

  static int _compare(String left, String right) {
    final a = left.split('.').map(int.parse).toList();
    final b = right.split('.').map(int.parse).toList();
    for (var index = 0; index < 3; index++) {
      final order = a[index].compareTo(b[index]);
      if (order != 0) return order;
    }
    return 0;
  }
}
