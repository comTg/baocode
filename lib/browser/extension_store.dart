import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../platform/data_dir.dart';
import '../platform/release_assets_io.dart';
import '../platform/release_repository.dart';
import '../workspace/editor_launcher.dart' show openExternal;
import 'browser_bridge.dart';

/// Where BaoCode's browser extension is distributed.
abstract final class ExtensionStore {
  /// The extension's page, by its id: the store's address for it.
  static final fallback = Uri.https(
    'chromewebstore.google.com',
    '/detail/${BrowserBridge.extensionIds.first}',
  );

  /// The store's page as last known: fetched, or kept; [fallback] before.
  static Uri get page => _page ?? fallback;
  static Uri? _page;

  static Future<Uri>? _fetched;

  /// Fetches the store's page, once a run (again after [reset]); [page]
  /// is it once done. Never fails: what was kept, or [fallback].
  static Future<Uri> fetch({
    @visibleForTesting Uri? from,
    @visibleForTesting String? cacheDir,
  }) => _fetched ??= _fetch(from, cacheDir);

  /// [fetch]'s page, waiting for it [patience] at most: a click opens the
  /// page then, the one known so far if the site is slow.
  static Future<Uri> resolve({
    Duration patience = const Duration(seconds: 2),
  }) => fetch().timeout(patience, onTimeout: () => page);

  /// Opens the store's page in the user's browser.
  static Future<void> openPage() async => openExternal('${await resolve()}');

  /// Opens the latest unpacked zip, or the release list if unavailable.
  static Future<void> openZip() async {
    final client = HttpClient()..connectionTimeout = _timeout;
    Uri? zip;
    try {
      zip = await _releaseAsset(
        client,
        (name) =>
            name.startsWith('BaoCode-browser-') &&
            name.endsWith('.zip') &&
            !name.endsWith('-store.zip'),
      );
    } on Object catch (error) {
      debugPrint('extension release: $error');
    } finally {
      client.close(force: true);
    }
    await openExternal(zip?.toString() ?? releasePageUrl);
  }

  static Future<Uri?> _releaseAsset(
    HttpClient client,
    bool Function(String) assetMatches,
  ) => findReleaseAsset(
    client,
    tagMatches: (tag) => tag.startsWith('extension-v'),
    assetMatches: assetMatches,
    timeout: _timeout,
  );

  @visibleForTesting
  static void reset() {
    _page = null;
    _fetched = null;
  }

  static Future<Uri> _fetch(Uri? from, String? cacheDir) async {
    final kept = File(
      p.join(cacheDir ?? DataDirectory.current.cacheDir, 'browser', 'store'),
    );
    try {
      if (_valid(await kept.readAsString()) case final url?) _page = url;
    } on FileSystemException {
      // None kept yet.
    }
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 5);
    try {
      final url =
          from ??
          await _releaseAsset(client, (name) => name == 'extension.json');
      if (url == null) return page;
      final request = await client.getUrl(url).timeout(_timeout);
      final response = await request.close().timeout(_timeout);
      if (response.statusCode != HttpStatus.ok) {
        await response.drain<void>();
        return page;
      }
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(_timeout);
      final store = switch (jsonDecode(text)) {
        {'store': final String store} => _valid(store),
        _ => null,
      };
      if (store != null && store != _page) {
        _page = store;
        await kept.parent.create(recursive: true);
        await writeFileAtomically(kept, '$store');
      }
    } on Object catch (error) {
      debugPrint('extension store: $error');
    } finally {
      client.close(force: true);
    }
    return page;
  }

  static const _timeout = Duration(seconds: 8);

  /// [text] as the store's page: https, on the store's own hosts.
  static Uri? _valid(String text) => switch (Uri.tryParse(text.trim())) {
    final url?
        when url.scheme == 'https' &&
            (url.host == 'chromewebstore.google.com' ||
                url.host == 'chrome.google.com') =>
      url,
    _ => null,
  };
}
