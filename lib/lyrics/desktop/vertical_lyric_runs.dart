import 'package:flutter/widgets.dart' show StringCharacters;

typedef VerticalRun = ({String text, bool sideways, int start});
final _alphaNumeric = RegExp(r'[\p{L}\p{Nd}]', unicode: true);
const _punctuation = {0x2c, 0x2e, 0x3f, 0x21, 0x3b, 0x3a};
bool _canJoin(int cp) {
  if (cp >= 0xff01 && cp <= 0xff5e) return !_punctuation.contains(cp - 0xfee0);
  if ((cp >= 0x3008 && cp <= 0x3011) ||
      (cp >= 0x3014 && cp <= 0x301b) ||
      cp == 0xff62 ||
      cp == 0xff63) {
    return true;
  }
  if (cp >= 0x2e80) return false;
  // Java Character.isWhitespace (not NBSP), except that ASCII spaces join a run.
  return !(cp >= 9 && cp <= 13 ||
      cp >= 28 && cp <= 31 ||
      cp == 0x1680 ||
      cp >= 0x2000 && cp <= 0x200a && cp != 0x2007 ||
      cp == 0x2028 ||
      cp == 0x2029 ||
      cp == 0x205f);
}

/// LX Music X's mixed vertical writing rules, retaining UTF-16 source offsets
/// for karaoke selection. Keep combined glyphs (notably emoji) intact.
List<VerticalRun> verticalLyricRuns(String text) {
  final result = <VerticalRun>[];
  final pending = <String>[];
  var offset = 0, start = 0;
  void flush() {
    if (pending.isEmpty) return;
    final run = pending.join();
    if (_alphaNumeric.hasMatch(run)) {
      result.add((text: run, sideways: true, start: start));
    } else {
      var at = start;
      for (final c in pending) {
        result.add((
          text: c,
          sideways: !_punctuation.contains(c.runes.first),
          start: at,
        ));
        at += c.length;
      }
    }
    pending.clear();
  }

  for (final glyph in text.characters) {
    if (_canJoin(glyph.runes.first) &&
        !glyph.contains('\u20e3') &&
        !glyph.contains('\ufe0f')) {
      if (pending.isEmpty) start = offset;
      pending.add(glyph);
    } else {
      flush();
      result.add((text: glyph, sideways: false, start: offset));
    }
    offset += glyph.length;
  }
  flush();
  return result;
}
