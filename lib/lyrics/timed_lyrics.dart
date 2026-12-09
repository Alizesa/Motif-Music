/// Original lyric text is kept in memory only; timestamps are milliseconds on
/// the audio timeline, independent of the provider that supplied its bytes.
final class TimedLyrics {
  TimedLyrics(Iterable<LyricLine> lines)
    : lines = List.unmodifiable(lines),
      notice = null;
  TimedLyrics.instrumental()
    : lines = const [],
      notice = LyricNotice.instrumental;
  TimedLyrics.noLyrics() : lines = const [], notice = LyricNotice.noLyrics;
  final LyricNotice? notice;
  bool get instrumental => notice == LyricNotice.instrumental;
  late final bool hasWordTiming = lines.any((line) => line.words.isNotEmpty);
  final List<LyricLine> lines;
  late final bool hasTranslation = lines.any(
    (line) => line.translation != null,
  );
  late final bool hasRomanization = lines.any(
    (line) => line.romanization != null,
  );

  int lineAt(int ms) => _lastStarted(lines.length, ms, (i) => lines[i].startMs);
}

final class LyricLine {
  LyricLine(
    this.startMs,
    this.text, {
    Iterable<LyricWord> words = const [],
    this.translation,
    this.romanization,
  }) : words = List.unmodifiable(words);
  final int startMs;
  final String text;
  final String? translation, romanization;
  final List<LyricWord> words;
  int wordAt(int ms) => _lastStarted(words.length, ms, (i) => words[i].startMs);
}

final class LyricWord {
  const LyricWord(this.startMs, this.endMs, this.text);
  final int startMs, endMs;
  double progressAt(double ms) {
    if (ms < startMs) return 0;
    if (ms >= endMs) return 1;
    return (ms - startMs) / (endMs - startMs);
  }

  final String text;
}

int _lastStarted(int length, int ms, int Function(int) start) {
  var lo = 0, hi = length;
  while (lo < hi) {
    final mid = (lo + hi) ~/ 2;
    if (start(mid) <= ms) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo - 1;
}

enum LyricNotice { instrumental, noLyrics }
