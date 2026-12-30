import 'package:baocode/models/model_provider.dart';
import 'package:baocode/models/model_providers.dart';
import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:flutter_test/flutter_test.dart';

class _Settings extends ChangeNotifier {
  _Settings(this.values);

  final Map<String, Object?> values;
  int writes = 0;

  ModelProviders open() => ModelProviders(
    read: (key) => values[key],
    write: (key, value) async {
      writes++;
      values[key] = value;
      notifyListeners();
    },
    changes: this,
  );
}

void main() {
  Map<String, Object?> provider(
    String id,
    String protocol, {
    bool enabled = true,
  }) => {
    'id': id,
    'name': id,
    'protocol': protocol,
    if (!enabled) 'enabled': false,
    'models': [
      {'id': 'one'},
    ],
  };

  Map<String, Object?> kept() => provider('kept', 'openai-chat');

  test('an upstream that became a plugin is not read as an Anthropic one', () {
    for (final protocol in ['qoder-acp', 'qoder-cn-acp', 'grok-acp']) {
      expect(ModelProvider.fromJson(provider('old', protocol)), isNull);
    }
  });

  test('Qoder and Grok Build upstreams give way to their plugins', () async {
    final settings = _Settings({
      ModelProviders.providersKey: [
        provider('provider-2', 'qoder-acp'),
        provider('grok-build', 'grok-acp', enabled: false),
        provider('cn', 'qoder-cn-acp'),
        kept(),
      ],
      ModelProviders.defaultKey: '@provider-2/one',
      ModelProviders.auxiliaryKey: '@kept/one',
    });
    final providers = settings.open();
    addTearDown(providers.dispose);

    expect(providers.providers.map((provider) => provider.id), ['kept']);
    expect(providers.defaultModel, '@plugin:qoder/one');
    expect(providers.auxiliaryModel, '@kept/one');
    expect(providers.remapLegacyModelRef('@grok-build/x'), '@plugin:grok/x');
    expect(providers.remapLegacyModelRef('@cn/one'), '@cn/one');
    // Grok Build was turned off, Qoder CN has no plugin.
    expect(providers.pluginsToInstall, {'qoder'});
    expect(providers.hasLegacyAgyProvider, isFalse);

    await providers.migrateLegacyAgy();
    expect(settings.values[ModelProviders.providersKey], [kept()]);
    expect(settings.values[ModelProviders.defaultKey], '@plugin:qoder/one');
    expect(settings.values[ModelProviders.legacyPluginProvidersKey], {
      'provider-2': 'qoder',
      'grok-build': 'grok',
    });
    expect(
      settings.values.containsKey(ModelProviders.legacyAgyProviderIdsKey),
      isFalse,
    );
    expect(providers.pluginsToInstall, {'qoder'});

    // It could not be installed (no network for Bun, say): asked for again
    // as the app next opens, till it is.
    final offline = settings.open();
    addTearDown(offline.dispose);
    expect(offline.pluginsToInstall, {'qoder'});
    await offline.pluginsInstalled(const {});
    expect(settings.values[ModelProviders.pluginsToInstallKey], ['qoder']);
    await offline.pluginsInstalled({'qoder'});
    expect(offline.pluginsToInstall, isEmpty);
    expect(settings.values[ModelProviders.pluginsToInstallKey], isNull);

    // The next time the app opens: old conversations' models still lead to
    // the plugin, nothing is written or installed again.
    final writes = settings.writes;
    final reopened = settings.open();
    addTearDown(reopened.dispose);
    expect(
      reopened.remapLegacyModelRef('@provider-2/one'),
      '@plugin:qoder/one',
    );
    expect(reopened.pluginsToInstall, isEmpty);
    await pumpEventQueue();
    expect(settings.writes, writes);
  });

  test('an upstream added under an old id again is itself', () async {
    final settings = _Settings({
      ModelProviders.legacyPluginProvidersKey: {'provider-2': 'qoder'},
      ModelProviders.providersKey: [provider('provider-2', 'openai-chat')],
      ModelProviders.defaultKey: '@provider-2/one',
    });
    final providers = settings.open();
    addTearDown(providers.dispose);
    expect(providers.defaultModel, '@provider-2/one');
    await pumpEventQueue();
    expect(settings.values[ModelProviders.defaultKey], '@provider-2/one');
  });
}
