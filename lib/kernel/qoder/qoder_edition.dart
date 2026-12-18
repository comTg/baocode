/// The two official Qoder CLIs are separate agents, not interchangeable
/// model endpoints. Their login state and native session IDs belong to their
/// own edition.
enum QoderEdition {
  global(
    'Qoder',
    'qoder-acp',
    'qoder',
    'qodercli',
    'QODER_PERSONAL_ACCESS_TOKEN',
    'QODER_EXPOSE_TOKEN_USAGE',
    'docs.qoder.com',
  ),
  cn(
    'Qoder CN',
    'qoder-cn-acp',
    'qodercn',
    'qoderclicn',
    'QODERCN_PERSONAL_ACCESS_TOKEN',
    'QODERCN_EXPOSE_TOKEN_USAGE',
    'docs.qoder.cn',
  );

  const QoderEdition(
    this.label,
    this.kernelId,
    this.command,
    this.nativeAlias,
    this.tokenVariable,
    this.usageVariable,
    this.docsHost,
  );

  final String label;
  final String kernelId;
  final String command;
  final String nativeAlias;
  final String tokenVariable;
  final String usageVariable;
  final String docsHost;

  String get acpDocs => 'https://$docsHost/cli/acp';

  List<String> executables({required bool windows}) => windows
      ? ['$command.exe', '$nativeAlias.exe', '$command.cmd', '$nativeAlias.cmd']
      : [command, nativeAlias];

  static QoderEdition? ofKernelId(Object? id) =>
      values.where((edition) => edition.kernelId == id).firstOrNull;
}
