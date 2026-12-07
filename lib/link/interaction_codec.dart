import '../kernel/kernel_types.dart';

/// What the agent waits on the user for, shared with a paired device, and
/// that device's answer back.
abstract final class InteractionCodec {
  static Map<String, Object?> encode(InteractionRequest request) =>
      switch (request) {
        QuestionRequest(:final questions) => {
          't': 'question',
          'id': request.id,
          'title': request.title,
          'questions': [
            for (final question in questions)
              {
                'prompt': question.prompt,
                if (question.header.isNotEmpty) 'header': question.header,
                'options': [
                  for (final option in question.options)
                    {
                      'label': option.label,
                      if (option.description.isNotEmpty)
                        'description': option.description,
                      'preview': ?option.preview,
                    },
                ],
                if (question.allowMultiple) 'multiple': true,
                if (question.allowOther) 'other': question.otherLabel ?? '',
              },
          ],
        },
        ApprovalRequest() => {
          't': 'approval',
          'id': request.id,
          'title': request.title,
          'tool': request.toolName,
          'reason': ?request.reason,
          'always': ?request.alwaysAllowLabel,
          if (request.preview case final preview?)
            'preview': switch (preview) {
              CommandPreview(:final command, :final description) => {
                't': 'command',
                'command': command,
                'description': ?description,
              },
              DiffPreview(:final path, :final lines) => {
                't': 'diff',
                'path': path,
                'lines': [
                  for (final line in lines)
                    [line.type.index, line.lineNumber, line.text],
                ],
              },
              TextPreview(:final text) => {'t': 'text', 'text': text},
            },
        },
      };

  /// Null for an incomplete request: omitting even one question would
  /// misalign the answer with the questions on the host.
  static QuestionRequest? decodeQuestion(Object? json) {
    if (json
        case {
          't': 'question',
          'id': final String id,
          'title': final String title,
          'questions': final List questions,
        }
        when id.isNotEmpty && questions.isNotEmpty) {
      final decoded = <Question>[];
      for (final entry in questions) {
        if (entry is! Map ||
            entry['prompt'] is! String ||
            entry['options'] is! List) {
          return null;
        }
        final options = <QuestionOption>[];
        for (final option in entry['options'] as List) {
          if (option case {'label': final String label}) {
            options.add(
              QuestionOption(
                label,
                description: _string(option['description']) ?? '',
                preview: _string(option['preview']),
              ),
            );
          } else {
            return null;
          }
        }
        final other = _string(entry['other']);
        if (options.isEmpty && other == null) return null;
        decoded.add(
          Question(
            prompt: entry['prompt'] as String,
            header: _string(entry['header']) ?? '',
            options: options,
            allowMultiple: entry['multiple'] == true,
            allowOther: other != null,
            otherLabel: other == '' ? null : other,
          ),
        );
      }
      return QuestionRequest(id: id, title: title, questions: decoded);
    }
    return null;
  }

  static Map<String, Object?> encodeAnswer(InteractionAnswer answer) =>
      switch (answer) {
        QuestionAnswer(:final skipped, :final picks) => {
          't': 'question',
          if (skipped) 'skipped': true else 'picks': picks,
        },
        ApprovalAnswer(:final decision, :final message) => {
          't': 'approval',
          'decision': decision.name,
          'message': ?message,
        },
      };

  /// The paired device's answer; null when it does not say one.
  static InteractionAnswer? decodeAnswer(Object? json) => switch (json) {
    {'t': 'question', 'skipped': true} => const QuestionAnswer(
      [],
      skipped: true,
    ),
    {'t': 'question', 'picks': final List picks}
        when picks.every(
          (pick) => pick is List && pick.every((value) => value is String),
        ) =>
      QuestionAnswer([
        for (final pick in picks) List<String>.from(pick as List),
      ]),
    {'t': 'approval', 'decision': final String decision} =>
      switch (ApprovalDecision.values.asNameMap()[decision]) {
        final decision? => ApprovalAnswer(
          decision,
          message: _string(json['message']),
        ),
        null => null,
      },
    _ => null,
  };

  static String? _string(Object? value) => value is String ? value : null;
}
