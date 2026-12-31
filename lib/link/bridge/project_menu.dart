part of '../workspace_bridge.dart';

/// What a project's menu on a paired computer does to it here.
extension _ProjectMenu on WorkspaceBridge {
  Object? _projectAction(String method, Map<String, Object?> params) {
    final project = _project(params['project']);
    switch (method) {
      case LinkMethods.renameProject:
        final name = params['name'];
        if (name is! String) {
          throw const LinkRemoteException('bad', 'Not a name');
        }
        if (workspace.workspaceOf(project) case final multi?) {
          // It has no folder to be called after.
          if (name.trim().isEmpty) {
            throw const LinkRemoteException('bad', 'Not a name');
          }
          workspace.updateWorkspace(multi, name: name);
        } else {
          workspace.renameProject(project, name);
        }
      case LinkMethods.setProjectIcon:
        final json = params['icon'];
        final icon = ProjectIcon.fromJson(json);
        // A picture is of the asking computer's library, not of this one's.
        if (json != null && (icon == null || icon is LibraryIcon)) {
          throw const LinkRemoteException('bad', 'Not an icon');
        }
        workspace.setIcon(project, icon, remember: false);
      case LinkMethods.archiveProject:
        workspace.archiveAll(project);
      default:
        throw const LinkRemoteException(LinkErrors.unsupported, 'Menu');
    }
    return null;
  }

  /// [LinkMethods.hideProject]: off the list, or back on it.
  void _hideProject(Map<String, Object?> params) {
    final id = params['project'];
    if (params['hidden'] != false) return workspace.hideProject(_project(id));
    final hidden = workspace.projects
        .where((project) => project.path == id)
        .firstOrNull;
    if (hidden == null) {
      throw LinkRemoteException(LinkErrors.notFound, 'No project $id');
    }
    workspace.showProject(hidden);
  }
}
