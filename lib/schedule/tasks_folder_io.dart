import 'dart:io';

import 'package:path/path.dart' as p;

import '../platform/app_paths.dart';

/// `~/BaoCode/Tasks`; null without a home.
String? get tasksFolder {
  final home = AppPaths.home(Platform.environment);
  return home.isEmpty ? null : p.join(home, 'BaoCode', 'Tasks');
}

void makeFolder(String path) => Directory(path).createSync(recursive: true);
