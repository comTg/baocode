/// Opts in to the native Codex agent, not the ChatGPT model provider.
abstract final class CodexAgentSetting {
  static const key = 'chat.codexAgent.enabled';

  static bool enabled(Object? value) => value == true;
}
