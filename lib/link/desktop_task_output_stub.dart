import 'package:bao_link/bao_link.dart';

import '../ide/file_service.dart';

Future<({String text, bool truncated})> desktopTaskTail(
  IdeFileService files,
  String path,
) async => throw const LinkRemoteException(
  LinkErrors.unsupported,
  'Task output needs the desktop host',
);
