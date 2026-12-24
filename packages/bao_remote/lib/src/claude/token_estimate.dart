/// About how many tokens [text] comes to: four characters of Latin text a
/// token, about one of CJK.
int estimateTokens(String text) {
  var ascii = 0;
  var other = 0;
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) < 0x80) {
      ascii++;
    } else {
      other++;
    }
  }
  return (ascii / 4 + other * 0.8).ceil();
}

/// The tokens [value] (JSON) comes to as text: its strings, its keys.
int jsonTokens(Object? value) {
  var ascii = 0;
  var other = 0;
  void walk(Object? value) {
    switch (value) {
      case final String text:
        for (var i = 0; i < text.length; i++) {
          if (text.codeUnitAt(i) < 0x80) {
            ascii++;
          } else {
            other++;
          }
        }
        ascii += 2;
      case final Map<Object?, Object?> map:
        for (final MapEntry(:key, :value) in map.entries) {
          ascii += '$key'.length + 3;
          walk(value);
        }
      case final List<Object?> list:
        for (final item in list) {
          walk(item);
          ascii++;
        }
      case null:
        ascii += 4;
      default:
        ascii += '$value'.length;
    }
  }

  walk(value);
  return (ascii / 4 + other * 0.8).ceil();
}

/// A picture or a document: about what one comes to, whatever its size.
const mediaTokens = 1500;

/// A result's tokens in its place in a session's outline, which has no
/// content (see `ClaudeSessions.outline`).
const resultTokensKey = 'estimatedTokens';

/// About how many tokens a tool call's result [content] comes to: an image
/// or a document as one ([mediaTokens]), not its base64 as text.
int estimateToolResultTokens(Object? content) {
  switch (content) {
    case null:
      return 0;
    case final String text:
      return estimateTokens(text);
    case final List<Object?> parts:
      var tokens = 0;
      for (final part in parts) {
        if (part case {'type': 'image' || 'document'}) {
          tokens += mediaTokens;
        } else if (part case {'text': final String text}) {
          tokens += estimateTokens(text);
        } else {
          tokens += jsonTokens(part);
        }
      }
      return tokens;
    case final Object other:
      return jsonTokens(other);
  }
}
