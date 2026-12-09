import 'dart:convert';

import '../../lyrics/timed_lyrics.dart';
import 'qq_qrc_codec.dart';

// Limits also bound the number of rows/spans that can reach the UI or cache.
const _maxRows = 1500, _maxWords = 8192;
final _lrc = RegExp(r'\[(\d{1,3}):([0-5]\d)(?:[.:](\d{1,3}))?\]');
final _qrc = RegExp(r'^\[(\d{1,8}),(\d{1,8})\]');
final _word = RegExp(r'\((\d{1,8}),(\d{1,8})\)');
final _offset = RegExp(
  r'^\[offset:\s*([+-]?\d{1,7})\s*\]$',
  caseSensitive: false,
  multiLine: true,
);
final _entity = RegExp(
  r'&(amp|lt|gt|quot|apos|nbsp|#\d{1,7}|#x[\da-fA-F]{1,6});',
);
final _attribute = RegExp(r'''\bLyricContent\s*=\s*(["'])''');

// Some QRC documents contain literal quotation marks inside LyricContent.
final _endDouble = RegExp(r'"(?=\s*(?:/?>|[\w:.-]+\s*=))');
final _endSingle = RegExp(r"'(?=\s*(?:/?>|[\w:.-]+\s*=))");

String _unescape(String s) => s.replaceAllMapped(_entity, (m) {
  final name = m[1]!;
  final named = const {
    'amp': '&',
    'lt': '<',
    'gt': '>',
    'quot': '"',
    'apos': "'",
    'nbsp': ' ',
  }[name];
  if (named != null) return named;
  final value = name.startsWith('#x')
      ? int.parse(name.substring(2), radix: 16)
      : int.parse(name.substring(1));
  return value > 0 && value <= 0x10ffff && !(value >= 0xd800 && value <= 0xdfff)
      ? String.fromCharCode(value)
      : '';
});

String _content(Object? raw) {
  if (raw is! String || raw.length > qqLyricFieldLimit) return '';
  var s = raw.trim();
  if (s.isEmpty) return s;
  if (isPackedQqLyric(s)) s = unpackQqLyric(s).trim();
  if (_notice(s) != null) return s;
  if (!s.contains('[') && !s.startsWith('<') && !s.startsWith('&')) {
    try {
      s = utf8.decode(base64.decode(s.replaceAll(RegExp(r'\s+'), ''))).trim();
    } on FormatException {
      return '';
    }
  }
  if (_notice(s) != null) return s;
  if (s.startsWith('&lt;')) s = _unescape(s);
  if (s.startsWith('<')) {
    final attr = _attribute.firstMatch(s);
    if (attr == null) return '';
    final tail = attr[1] == '"' ? _endDouble : _endSingle;
    final close = tail.allMatches(s, attr.end).firstOrNull;
    if (close == null) return '';
    final end = close.start;
    s = s.substring(attr.end, end);
  }
  return _unescape(s).replaceAll('\r\n', '\n').replaceAll('\r', '\n');
}

final _placeholder = RegExp(r'^/+$');
bool _usable(String text) => text.isNotEmpty && !_placeholder.hasMatch(text);

List<LyricLine> _parse(String data, {bool keepWords = false}) {
  final delta = int.tryParse(_offset.firstMatch(data)?[1] ?? '') ?? 0;
  int corrected(int value) => (value - delta).clamp(0, 86400000);
  final found = <int, LyricLine>{};
  var wordsLeft = _maxWords;
  for (final rawLine in const LineSplitter().convert(data)) {
    if (found.length >= _maxRows) break;
    final line = rawLine.trim();
    if (line.length > 4096 || !line.startsWith('[')) continue;
    final head = _qrc.firstMatch(line);
    if (head != null) {
      final start = int.parse(head[1]!);
      // The nominal line duration can end before its last sung syllable.
      final body = line.substring(head.end);
      final plain = StringBuffer();
      final words = <LyricWord>[];
      var pos = 0, last = start;
      var timed = keepWords;
      for (final m in _word.allMatches(body)) {
        final part = body.substring(pos, m.start);
        plain.write(part);
        pos = m.end;
        final at = int.parse(m[1]!);
        final end = at + int.parse(m[2]!);
        if (at < last ||
            end > 86400000 ||
            words.length >= 256 ||
            words.length >= wordsLeft) {
          timed = false;
        }
        if (timed && part.isNotEmpty) {
          words.add(LyricWord(corrected(at), corrected(end), part));
        }
        last = at;
      }
      final rest = body.substring(pos);
      plain.write(rest);
      if (rest.trim().isNotEmpty) timed = false;
      final text = plain.toString().trim();
      final ms = corrected(start);
      if (_usable(text) && !found.containsKey(ms)) {
        found[ms] = LyricLine(ms, text, words: timed ? words : const []);
        if (timed) wordsLeft -= words.length;
      }
    } else {
      // Multiple leading timestamps repeat the same line; bracketed words in
      // the actual lyric must not be mistaken for time tags.
      final starts = <int>[];
      var pos = 0;
      while (starts.length < 64) {
        final m = _lrc.matchAsPrefix(line, pos);
        if (m == null) break;
        starts.add(
          corrected(
            (int.parse(m[1]!) * 60 + int.parse(m[2]!)) * 1000 +
                int.parse((m[3] ?? '').padRight(3, '0')),
          ),
        );
        pos = m.end;
      }
      final text = line.substring(pos).trim();
      if (!_usable(text)) continue;
      for (final ms in starts) {
        if (found.length >= _maxRows) break;
        found.putIfAbsent(ms, () => LyricLine(ms, text));
      }
    }
  }
  return found.values.toList()..sort((a, b) => a.startMs.compareTo(b.startMs));
}

/// Align auxiliary text to its closest original line, without ever moving an
/// original timestamp. Each auxiliary line is assigned at most once.
Map<int, String> _align(List<LyricLine> rows, List<LyricLine> extra) {
  final result = <int, String>{}, distance = <int, int>{};
  var index = 0;
  for (final e in extra) {
    while (index + 1 < rows.length &&
        (rows[index + 1].startMs - e.startMs).abs() <
            (rows[index].startMs - e.startMs).abs()) {
      index++;
    }
    final row = rows[index];
    final diff = (row.startMs - e.startMs).abs();
    if (diff <= 600 && e.text != row.text && diff < (distance[index] ?? 601)) {
      result[index] = e.text;
      distance[index] = diff;
    }
  }
  return result;
}

// Whole provider notices only. A title, a genre, an empty response or a
// mention of an instrumental break in real lyrics is not evidence.
final _noticePunctuation = RegExp(r'[\s，,。.!！：:【】\[\]]');
LyricNotice? _notice(String text) {
  if (text.length > 80) return null;
  final token = text.toLowerCase().replaceAll(_noticePunctuation, '');
  return switch (token) {
    '纯音乐' ||
    '纯音乐无歌词' ||
    '纯音乐请欣赏' ||
    '纯音乐请您欣赏' ||
    '此歌曲为没有填词的纯音乐请您欣赏' ||
    '此歌曲为没有填词的纯音乐请欣赏' ||
    '純音樂' ||
    '純音樂請欣賞' ||
    'instrumental' => LyricNotice.instrumental,
    '暂无歌词' ||
    '无歌词' ||
    '歌詞暫缺' ||
    '暂无同步歌词' ||
    '歌词暂缺' ||
    'nolyrics' ||
    'nolyricsavailable' => LyricNotice.noLyrics,
    _ => null,
  };
}

TimedLyrics parseQqLyrics(Map<String, Object?> data) {
  var original = <LyricLine>[];
  LyricNotice? notice;
  for (final field in ['lyric', 'qrc']) {
    if (field == 'qrc' && data['qrc'] == data['lyric']) break;
    final content = _content(data[field]);
    final rows = _parse(content, keepWords: true);
    final markers = {for (final row in rows) _notice(row.text)};
    final marker =
        _notice(content) ??
        (markers.isNotEmpty && !markers.contains(null)
            ? (markers.contains(LyricNotice.instrumental)
                  ? LyricNotice.instrumental
                  : LyricNotice.noLyrics)
            : null);
    if (marker != null) {
      if (notice != LyricNotice.instrumental) notice = marker;
    } else if (rows.any((r) => r.words.isNotEmpty)) {
      original = rows;
      break;
    } else if (original.isEmpty) {
      original = rows;
    }
  }
  if (original.isEmpty) {
    return switch (notice) {
      LyricNotice.instrumental => TimedLyrics.instrumental(),
      LyricNotice.noLyrics => TimedLyrics.noLyrics(),
      null => TimedLyrics(const []),
    };
  }
  final translations = _align(original, _parse(_content(data['trans'])));
  final romanized = _align(original, _parse(_content(data['roma'])));
  return TimedLyrics([
    for (var i = 0; i < original.length; i++)
      LyricLine(
        original[i].startMs,
        original[i].text,
        words: original[i].words,
        translation: translations[i],
        romanization: romanized[i],
      ),
  ]);
}
