import '../ide/git/git_checkout.dart' show ideSanitizeBranchName;
import '../ide/git/git_service.dart';
import '../remote/project_host.dart';
import '../remote/remote_services.dart' show remoteGitService;
import '../remote/ssh_host.dart';
import 'chat_branch_bar.dart' show ideNewWorktreePath;
import 'workspace.dart';

/// A worktree made for an agent's work, on a new branch of its own: its
/// folder on the project's host.
typedef AgentWorktree = ({String path, String branch});

IdeGitService _gitOf(Project project) => switch (ProjectHost.of(project.path)) {
  final SshHost host => remoteGitService(host, project.root),
  _ => IdeGitService(project.root),
};

/// Whether [project] can have an agent work in a worktree of its own: it
/// is in a repository, and not of several folders.
Future<bool> canHaveAgentWorktree(Workspace workspace, Project project) async {
  if (workspace.multiRootAt(project.path) != null) return false;
  try {
    return await _gitOf(project).repositoryRoot() != null;
  } on Object {
    return false;
  }
}

/// A worktree of [project]'s repository on a new [branch], beside its
/// folder, as the branch bar's New Worktree… makes them.
Future<AgentWorktree> newAgentWorktree(
  Workspace workspace,
  Project project,
  String branch,
) async {
  final name = ideSanitizeBranchName(branch);
  if (name.isEmpty) throw ArgumentError('"$branch" is no branch name.');
  if (workspace.multiRootAt(project.path) != null) {
    throw StateError(
      '${project.name} is a workspace of several folders: no worktree for '
      'it. Start it there and have it make one where it should.',
    );
  }
  final git = _gitOf(project);
  final worktrees = await git.worktrees();
  final main =
      worktrees.where((worktree) => worktree.main).firstOrNull?.path ??
      project.root;
  final path = ideNewWorktreePath(
    main,
    name,
    taken: [for (final worktree in worktrees) worktree.path],
    paths: ProjectHost.of(project.path).paths,
  );
  await git.addWorktree(path, newBranch: name);
  return (path: path, branch: name);
}

/// Takes away [worktree] of [project]'s, and its branch, as far as nothing
/// is lost by it: kept with changes or files not committed; its branch,
/// with commits merged nowhere.
Future<void> clearAgentWorktree(Project project, AgentWorktree worktree) async {
  final git = _gitOf(project);
  try {
    await git.removeWorktree(worktree.path);
    await git.deleteBranch(worktree.branch);
  } on Object {
    // Something is there to keep, or it is gone already.
  }
}
