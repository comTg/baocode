import 'dart:convert';
import 'dart:io';

import 'release_repository.dart';

/// Finds an asset in the first published, stable release that matches.
Future<Uri?> findReleaseAsset(
  HttpClient client, {
  required bool Function(String) tagMatches,
  required bool Function(String) assetMatches,
  required Duration timeout,
}) async {
  const pageSize = 100;
  for (var page = 1; ; page++) {
    final uri = Uri.https(
      'api.github.com',
      '/repos/$releaseRepository/releases',
      {'per_page': '$pageSize', 'page': '$page'},
    );
    final request = await client.getUrl(uri).timeout(timeout);
    request.headers.set(
      HttpHeaders.acceptHeader,
      'application/vnd.github+json',
    );
    final response = await request.close().timeout(timeout);
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>().timeout(timeout);
      throw HttpException('HTTP ${response.statusCode}', uri: uri);
    }
    final releases = jsonDecode(
      await response.transform(utf8.decoder).join().timeout(timeout),
    ) as List<Object?>;
    for (final release in releases) {
      if (release
          case {
            'tag_name': final String tag,
            'draft': false,
            'prerelease': false,
            'assets': final List<Object?> assets,
          }
          when tagMatches(tag)) {
        for (final asset in assets) {
          if (asset case {'name': final String name} when assetMatches(name)) {
            return Uri(
              scheme: 'https',
              host: 'github.com',
              pathSegments: [
                ...releaseRepository.split('/'),
                'releases',
                'download',
                tag,
                name,
              ],
            );
          }
        }
      }
    }
    if (releases.length < pageSize) return null;
  }
}
