import 'package:bao_markdown/bao_markdown.dart';
import 'package:flutter/services.dart';

import 'composer_embeds.dart';

/// The composer's text being edited: plain text, not markdown, its things
/// (tags, pictures' references, a paste's…) atoms in it, each a
/// [ComposerEmbed] the caret skips and Backspace deletes whole.
///
/// What an input method changes is told it with each thing one character
/// (see [MdAtoms.shown]): one that gives back what precedes what it
/// composes (an inline emoji's suggestion) leaves those things be, and
/// nothing it types becomes one.
class ComposerController extends MarkdownController {
  ComposerController({super.text, super.selection}) : super(plain: true);

  /// The text as it shows, each thing one character (U+FFFC).
  String get shownText => composerShownText(text);

  /// The text as the message says it, each thing as its text.
  String get plainText => composerPlainText(text);

  /// The things in the text, with where each is.
  Iterable<({int start, int end, ComposerEmbed embed})> get embeds =>
      composerEmbedsIn(text);

  /// Where [offset] of the text is in [shownText] (inside a thing, at its
  /// start).
  int shownOffset(int offset) {
    var shown = offset;
    for (final run in MdAtoms.parse(text)) {
      if (run.start >= offset) break;
      shown -= offset >= run.end ? run.end - run.start - 1 : offset - run.start;
    }
    return shown;
  }

  /// The offset of the text where [shown], an offset of [shownText], is.
  int offsetOfShown(int shown) {
    var offset = shown;
    for (final run in MdAtoms.parse(text)) {
      if (run.start >= offset) break;
      offset += run.end - run.start - 1;
    }
    return offset;
  }

  /// Inserts tags as one undoable edit, at [at] or in place of the selection.
  /// The trailing space keeps an inline widget from ending the line.
  void insertTags(Iterable<ComposerEmbed> tags, {int? at}) {
    if (tags.isEmpty) return;
    final selection = this.selection;
    final start = (at ?? (selection.isValid ? selection.start : length)).clamp(
      0,
      length,
    );
    final end = at == null && selection.isValid ? selection.end : start;
    final content = StringBuffer();
    if (start > 0 && substring(start - 1, start).trim().isNotEmpty) {
      content.write(' ');
    }
    for (final tag in tags) {
      content
        ..write(tag.atom)
        ..write(' ');
    }
    breakUndo();
    replace(start, end, content.toString());
    breakUndo();
  }

  /// Everything taken out, as one step of Undo's.
  void clear() {
    if (length == 0) return;
    breakUndo();
    replace(0, length, '', selection: const TextSelection.collapsed(offset: 0));
    breakUndo();
  }
}
