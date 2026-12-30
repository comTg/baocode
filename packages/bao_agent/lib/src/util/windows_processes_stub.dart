import 'process_tree.dart';

/// No dart:ffi (the web build): no processes either.
List<ProcessEntry> windowsProcesses(Iterable<int> roots) => const [];

bool windowsTerminate(ProcessEntry process) => false;
