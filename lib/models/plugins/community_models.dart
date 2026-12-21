import 'package:flutter/foundation.dart' show visibleForTesting;

import 'model_plugin_transport.dart' show ModelPluginSite;
import 'plugin_desktop_login.dart';
import 'plugin_preview.dart';
import 'plugin_preview_session.dart';

const Set<ModelPluginSite> _communityModelTestSites = <ModelPluginSite>{};
Set<ModelPluginSite> _testSites = _communityModelTestSites;

/// Replaces the compile-time approved sites with [sites] for this test only.
@visibleForTesting
void setCommunityModelSitesForTesting(Set<ModelPluginSite> sites) {
  _testSites = Set.unmodifiable(sites);
}

/// Whether [site] may offer community plugin models to agents.
bool communityModelSiteEnabled(ModelPluginSite site) =>
    pluginPatLoginApprovedSites.contains(site) || _testSites.contains(site);

/// The community plugin [site] a reserved preview provider id belongs to.
ModelPluginSite? communityModelSiteOfProvider(String? id) {
  for (final site in ModelPluginSite.values) {
    if (pluginPreviewProviderId(site) == id) return site;
  }
  return null;
}

/// The app's attached community preview session, if any.
class CommunityModels {
  CommunityModels._();

  static final CommunityModels instance = CommunityModels._();

  PluginPreviewSession? _current;

  PluginPreviewSession? get current => _current;

  void attach(PluginPreviewSession session) {
    _current = session;
  }

  void detach() {
    _current = null;
  }
}
