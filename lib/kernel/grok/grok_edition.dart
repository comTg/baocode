/// Identity of the Grok Build CLI
/// (`grok --permission-mode default agent --no-leader stdio`).
abstract final class GrokEdition {
  static const label = 'Grok Build';
  static const kernelId = 'grok-acp';
  static const command = 'grok';
  static const loginHint = 'grok login';

  /// Note kept beside a session with the CLI's session id and the last
  /// local message it synced.
  static const sessionNote = 'grok-acp-session';

  /// `--permission-mode default` must precede `agent`. Without it Grok can
  /// approve edits without sending `session/request_permission`.
  static const arguments = [
    '--permission-mode',
    'default',
    'agent',
    '--no-leader',
    'stdio',
  ];

  static List<String> executables({required bool windows}) =>
      windows ? ['grok.exe', 'grok.cmd'] : [command];
}
