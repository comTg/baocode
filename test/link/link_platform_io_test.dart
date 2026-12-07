import 'dart:io';

import 'package:baocode/link/link_platform_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test('a session branch reads HEAD each time, finding its worktree once', () {
    final temp = Directory.systemTemp.createTempSync('bao-session-branch-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final root = p.join(temp.path, 'repo');
    final git = p.join(root, '.git');
    final worktree = p.join(temp.path, 'review');
    final worktreeGit = p.join(git, 'worktrees', 'review');
    File write(String path, String content) => File(path)
      ..createSync(recursive: true)
      ..writeAsStringSync(content);

    write(p.join(git, 'HEAD'), 'ref: refs/heads/main\n');
    final head = write(p.join(worktreeGit, 'HEAD'), 'ref: refs/heads/topic\n');
    final dotGit = write(p.join(worktree, '.git'), 'gitdir: $worktreeGit\n');
    final registration = write(
      p.join(worktreeGit, 'gitdir'),
      '${dotGit.path}\n',
    );
    write(p.join(worktreeGit, 'commondir'), '../..\n');

    final platform = IoLinkPlatform();
    final inWorktree = p.join(worktree, 'src');
    expect(platform.sessionBranchOf(root, inWorktree), 'topic');

    // Polled again: the worktrees are not listed anew (its registration is
    // gone), but its HEAD is read again.
    registration.deleteSync();
    head.writeAsStringSync('ref: refs/heads/topic-2\n');
    expect(platform.sessionBranchOf(root, inWorktree), 'topic-2');
    // Another work path is looked up on its own: no longer registered.
    expect(platform.sessionBranchOf(root, p.join(worktree, 'lib')), 'main');

    // Its HEAD gone, the worktree is looked for again on the next call.
    head.deleteSync();
    expect(platform.sessionBranchOf(root, inWorktree), isNull);
    expect(platform.sessionBranchOf(root, inWorktree), 'main');
  });
}
