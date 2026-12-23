import 'package:flutter/foundation.dart';

import '../l10n/l10n.dart';
import '../workspace/workspace.dart';
import 'tasks_folder_stub.dart'
    if (dart.library.io) 'tasks_folder_io.dart'
    as platform;

/// Where the tasks of no project work: one folder for them all, so that a
/// run finds what the one before it left. To the workspace it is a project
/// as any other folder; the user is offered it as none.
abstract final class TasksFolder {
  /// `~/BaoCode/Tasks`, beside the stashes; null where there is none to be
  /// had (the web).
  static String? get path => under ?? platform.tasksFolder;

  /// In place of the user's own, under test.
  @visibleForTesting
  static String? under;

  /// Whether a task in [project] ([Project.path]) is one of no project.
  static bool holds(String project) => project == path;

  /// Makes the folder, if it is not there yet.
  static void make() {
    if (path case final path?) platform.makeFolder(path);
  }

  /// [project] as the user knows it.
  static String nameOf(Project project, AppLocalizations l10n) =>
      holds(project.path) ? l10n.newChatNoFolder : project.name;
}
