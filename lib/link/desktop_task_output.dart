import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:bao_link/bao_link.dart';

import '../ide/file_service.dart';

/// Only a bounded tail of a host-selected command log is read and sent.
Future<({String text, bool truncated})> desktopTaskTail(
  IdeFileService files,
  String path,
) async {
  const limit = LinkLimits.output;
  try {
    final Uint8List bytes;
    final int offset;
    if (files case final IdeRangeFiles remote) {
      final probe = await remote.readRange(path, 0, 0);
      var start = math.max(0, probe.size - limit);
      var tail = await remote.readRange(path, start, limit);
      // Rebase once if the log grew or rotated during the first request.
      final latest = math.max(0, tail.size - limit);
      if (latest != start) {
        start = latest;
        tail = await remote.readRange(path, start, limit);
      }
      bytes = tail.bytes;
      offset = start;
    } else {
      final file = File(path);
      if (!await file.exists()) return (text: '', truncated: false);
      final handle = await file.open();
      try {
        offset = math.max(0, await handle.length() - limit);
        await handle.setPosition(offset);
        bytes = await handle.read(limit);
      } finally {
        await handle.close();
      }
    }
    // Drop any UTF-8 continuation bytes at the cut.
    var start = 0;
    if (offset > 0) {
      while (start < bytes.length && (bytes[start] & 0xc0) == 0x80) {
        start++;
      }
    }
    return (
      text: utf8.decode(
        Uint8List.sublistView(bytes, start),
        allowMalformed: true,
      ),
      truncated: offset > 0,
    );
  } on IdeFileNotFoundException {
    return (text: '', truncated: false);
  }
}
