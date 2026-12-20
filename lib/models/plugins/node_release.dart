import 'dart:ffi' show Abi;

/// The Node.js LTS release this app installs when no usable Node is present.
const nodeVersion = '24.24.0';

/// The only origin Node archives may come from.
const nodeReleaseBaseUrl = 'https://nodejs.org/dist/v$nodeVersion/';

/// One platform build of [nodeVersion] from the built-in release manifest.
class NodeRelease {
  const NodeRelease({
    required this.os,
    required this.arch,
    required this.archiveName,
    required this.archiveSha256,
    required this.executableSha256,
    this.licenseSize,
  });

  /// `windows`, `macos`, or `linux`.
  final String os;

  /// `x64` or `arm64`.
  final String arch;

  final String archiveName;
  final String archiveSha256;
  final String executableSha256;

  /// Pinned unpacked LICENSE size in bytes, where officially verified.
  final int? licenseSize;

  String get platformKey => '$os-$arch';

  String get version => nodeVersion;

  bool get isWindows => os == 'windows';

  bool get isZip => archiveName.endsWith('.zip');

  String get executableName => isWindows ? 'node.exe' : 'node';

  String get archiveFolder {
    if (archiveName.endsWith('.tar.gz')) {
      return archiveName.substring(0, archiveName.length - '.tar.gz'.length);
    }
    if (archiveName.endsWith('.zip')) {
      return archiveName.substring(0, archiveName.length - '.zip'.length);
    }
    return archiveName;
  }

  /// Only the executable and the license are unpacked from the archive.
  String get executableMember =>
      isWindows ? '$archiveFolder/node.exe' : '$archiveFolder/bin/node';

  String get licenseMember => '$archiveFolder/LICENSE';

  Uri get url => Uri.parse('$nodeReleaseBaseUrl$archiveName');

  /// The built-in manifest for the six desktop targets.
  static const all = <String, NodeRelease>{
    'windows-x64': NodeRelease(
      os: 'windows',
      arch: 'x64',
      archiveName: 'node-v$nodeVersion-win-x64.zip',
      archiveSha256:
          '97cde0e6f2bfc44422cdb37ea507ca06f257b8bd70852ee532d44684e46561fc',
      executableSha256:
          '48d1892809ac34d21aed7b21b3fbf6d6a4273b34a6637215e02f2d8fcefcb38e',
      licenseSize: 160555,
    ),
    'windows-arm64': NodeRelease(
      os: 'windows',
      arch: 'arm64',
      archiveName: 'node-v$nodeVersion-win-arm64.zip',
      archiveSha256:
          'e182bd1026a6811c5ef22d8380dcc0bbb78006f752ee911f830f9b418e0da22f',
      executableSha256:
          'd195496fd982b3eb399836039a4e94a110c887aa500d33ac3e4c0a4f347de096',
      licenseSize: 160555,
    ),
    'macos-x64': NodeRelease(
      os: 'macos',
      arch: 'x64',
      archiveName: 'node-v$nodeVersion-darwin-x64.tar.gz',
      archiveSha256:
          '584e8ea7a28ae61bd74d550c23883026b6febf7c0def35588a0ff62128875272',
      executableSha256:
          '2e7ddcf69ddc3c213d7bf1e9d01cfa979e8b2d55473968f74c3f2f8d7de987b1',
      licenseSize: 157609,
    ),
    'macos-arm64': NodeRelease(
      os: 'macos',
      arch: 'arm64',
      archiveName: 'node-v$nodeVersion-darwin-arm64.tar.gz',
      archiveSha256:
          'a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14',
      executableSha256:
          '83f766c7d54f39f0f8f99bf6ae4364c1db505399c2fb270155d3d975d2789c37',
      licenseSize: 157609,
    ),
    'linux-x64': NodeRelease(
      os: 'linux',
      arch: 'x64',
      archiveName: 'node-v$nodeVersion-linux-x64.tar.gz',
      archiveSha256:
          'dde10a3a9dc4b3a942ecd0aef322dd9ed3ad869eebe7988cfba8101efd6ea937',
      executableSha256:
          '33a44002e9325102d5c6b62ded489d780fa5de598991538bc3c83187718ce48f',
      licenseSize: 157609,
    ),
    'linux-arm64': NodeRelease(
      os: 'linux',
      arch: 'arm64',
      archiveName: 'node-v$nodeVersion-linux-arm64.tar.gz',
      archiveSha256:
          'b6f6681e3560e4d61ffbcd6686e25640624276f4b6b28015647bbeee0fb9a5a8',
      executableSha256:
          'b8f5804352b9aa4f85b08680b5f0f9d98b3fa1f8962ba6666b81bc9d4e1bc04d',
      licenseSize: 157609,
    ),
  };

  static NodeRelease? forAbi(Abi abi) => switch (abi) {
    Abi.windowsX64 => all['windows-x64'],
    Abi.windowsArm64 => all['windows-arm64'],
    Abi.macosX64 => all['macos-x64'],
    Abi.macosArm64 => all['macos-arm64'],
    Abi.linuxX64 => all['linux-x64'],
    Abi.linuxArm64 => all['linux-arm64'],
    _ => null,
  };

  /// The approved executable SHA-256 for [abi]'s target, or null when the
  /// platform is unsupported.
  static String? executableSha256For(Abi abi) => forAbi(abi)?.executableSha256;
}
