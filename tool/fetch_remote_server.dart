// Downloads the remote server manifest and VERSION from a GitHub Release.
//
//   dart run tool/fetch_remote_server.dart [latest|RELEASE_TAG] [--out <dir>]
//
import 'dart:convert';
import 'dart:io';

import 'package:baocode/platform/release_assets_io.dart';
import 'package:baocode/platform/release_repository.dart';

Future<void> main(List<String> arguments) async {
  final root = File.fromUri(Platform.script).parent.parent.absolute;
  final at = arguments.indexOf('--out');
  final out = Directory(
    at >= 0 && at + 1 < arguments.length
        ? arguments[at + 1]
        : '${root.path}/build/remote-release',
  );
  final named = [
    for (final (i, argument) in arguments.indexed)
      if (!argument.startsWith('--') && (i == 0 || arguments[i - 1] != '--out'))
        argument,
  ];
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 30);
  try {
    final tag = named.firstOrNull ?? 'latest';
    final Uri? url;
    if (tag == 'latest') {
      _step('Finding the newest remote server release');
      url = await findReleaseAsset(
        client,
        tagMatches: (tag) =>
            tag.startsWith('server-') ||
            RegExp(r'^v\d+\.\d+\.\d+$').hasMatch(tag),
        assetMatches: (name) => name == 'servers.json',
        timeout: const Duration(seconds: 30),
      );
    } else {
      url = Uri.parse(
        '$releasePageUrl/download/${Uri.encodeComponent(tag)}/servers.json',
      );
    }
    if (url == null) _fail('No remote server manifest at $releasePageUrl.');

    _step('Taking $url');
    final servers = await _getJson(client, url);
    final version = servers['version'];
    if (version is! String ||
        !RegExp(r'^[A-Za-z0-9][A-Za-z0-9._+-]*$').hasMatch(version)) {
      _fail('$url does not identify a valid remote server version.');
    }
    final files = servers['files'] as Map<String, Object?>;
    for (final MapEntry(key: platform, :value) in files.entries) {
      final file = value as Map<String, Object?>;
      final url = Uri.parse('${file['url']}');
      final request = await client.headUrl(url);
      final response = await request.close();
      await response.drain<void>();
      if (response.statusCode != HttpStatus.ok ||
          response.contentLength != file['size']) {
        _fail(
          '$url is not served as servers.json says '
          '(HTTP ${response.statusCode}, ${response.contentLength} bytes, '
          'not ${file['size']}).',
        );
      }
      stdout.writeln('  $platform: $url');
    }

    // Nothing else there: a build left in it would be taken as this one.
    if (out.existsSync()) out.deleteSync(recursive: true);
    out.createSync(recursive: true);
    File('${out.path}/VERSION').writeAsStringSync('$version\n');
    File('${out.path}/servers.json').writeAsStringSync(
      '${const JsonEncoder.withIndent('  ').convert(servers)}\n',
    );
    _step('Done: ${out.path} ($version)');
  } finally {
    client.close(force: true);
  }
}

Future<Map<String, Object?>> _getJson(HttpClient client, Uri url) async {
  final request = await client.getUrl(url);
  final response = await request.close();
  final text = await response.transform(utf8.decoder).join();
  if (response.statusCode != HttpStatus.ok) {
    _fail(
      '$url: HTTP ${response.statusCode}'
      '${response.statusCode == HttpStatus.notFound ? ' (not published)' : ''}.',
    );
  }
  try {
    return jsonDecode(text) as Map<String, Object?>;
  } on Object {
    _fail('$url is not what was published (not a JSON object).');
  }
}

void _step(String message) => stdout.writeln('\n==> $message');

Never _fail(String message) {
  stderr.writeln('\n$message');
  exit(1);
}
