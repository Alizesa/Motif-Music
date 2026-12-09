import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../audio/controlled_pcm.dart';
import 'timed_lyrics.dart';

typedef LyricCacheEntry = ({DateTime until, TimedLyrics lyrics});

/// Disposable public catalog data, not a listening log. Files contain only
/// the validated reading model, never network responses, tickets or audio.
class LyricDiskCache {
  LyricDiskCache(
    this._base, {
    this.maxEntries = 256,
    this.maxBytes = 16 * 1024 * 1024,
  });
  final Future<Directory> Function() _base;
  final int maxEntries, maxBytes;
  static const _fileLimit = 1024 * 1024;
  static final _owned = RegExp(r'^[a-f0-9]{64}\.json$');
  static final _tempName = RegExp(r'^[a-f0-9]{64}\.\d+\.\d+\.tmp$');
  Future<void> _tail = Future.value();
  Future<Directory> _directory() async =>
      Directory.fromUri((await _base()).uri.resolve('motif-lyrics-v1'));
  String _hash(String key) => sha256.convert(utf8.encode(key)).toString();
  Future<T> _serial<T>(Future<T> Function() op) {
    final run = _tail.then((_) => op());
    _tail = run.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return run;
  }

  Future<LyricCacheEntry?> read(
    String key,
    DateTime now,
    PcmCancellation owner,
  ) => _serial(() async {
    try {
      if (owner.cancelled) return null;
      final dir = await _directory();
      if (await FileSystemEntity.type(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        return null;
      }
      final id = _hash(key);
      final f = File.fromUri(dir.uri.resolve('$id.json'));
      if (await FileSystemEntity.type(f.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      final stream = await f.open();
      late final List<int> bytes;
      try {
        final length = await stream.length();
        if (length > _fileLimit || length == 0) return null;
        bytes = await stream.read(length);
      } finally {
        await stream.close();
      }
      if (owner.cancelled) return null;
      final entry = jsonDecode(utf8.decode(bytes));
      if (entry is! Map ||
          entry['v'] != 1 ||
          entry['id'] != id ||
          entry['until'] is! int) {
        return null;
      }
      final untilMs = entry['until'] as int;
      if (untilMs <= now.millisecondsSinceEpoch ||
          untilMs > now.add(const Duration(days: 31)).millisecondsSinceEpoch) {
        return null;
      }
      final lyrics = _restore(entry);
      if (lyrics == null) return null;
      try {
        await f.setLastModified(now);
      } on FileSystemException {
        /* A read-only cache is still useful. */
      }
      return (
        until: DateTime.fromMillisecondsSinceEpoch(untilMs),
        lyrics: lyrics,
      );
    } on Exception {
      return null;
    }
  });

  Future<void> write(
    String key,
    LyricCacheEntry value,
    DateTime now,
  ) => _serial(() async {
    File? temp;
    try {
      final dir = await _directory();
      final type = await FileSystemEntity.type(dir.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        await dir.create(recursive: true);
      } else if (type != FileSystemEntityType.directory) {
        return;
      }
      final id = _hash(key), doc = value.lyrics;
      final bytes = utf8.encode(
        jsonEncode({
          'v': 1,
          'id': id,
          'until': value.until.millisecondsSinceEpoch,
          'instrumental': doc.instrumental,
          'lines': [
            for (final line in doc.lines)
              [
                line.startMs,
                line.text,
                line.translation,
                line.romanization,
                [
                  for (final w in line.words) [w.startMs, w.endMs, w.text],
                ],
              ],
          ],
        }),
      );
      if (bytes.length > _fileLimit || bytes.length > maxBytes) {
        return;
      }
      temp = File.fromUri(
        dir.uri.resolve('$id.$pid.${Random.secure().nextInt(1 << 31)}.tmp'),
      );
      await temp.writeAsBytes(bytes);
      final saved = await temp.rename(
        File.fromUri(dir.uri.resolve('$id.json')).path,
      );
      temp = null;
      await saved.setLastModified(now);
      // Evict by last use, without extending the content expiry on a hit.
      final files = <(File, FileStat)>[];
      var size = 0;
      await for (final f in dir.list(followLinks: false)) {
        if (f is! File) continue;
        final name = f.uri.pathSegments.last;
        if (!_owned.hasMatch(name)) {
          // A process can exit between writing and renaming. Leave other
          // instances' fresh temp files and all unrelated files alone.
          if (_tempName.hasMatch(name) &&
              (await f.lastModified()).isBefore(
                now.subtract(const Duration(days: 1)),
              )) {
            try {
              await f.delete();
            } on FileSystemException {
              /* Reclaimed concurrently. */
            }
          }
          continue;
        }
        final stat = await f.stat();
        if (stat.type != FileSystemEntityType.file) continue;
        size += stat.size;
        files.add((f, stat));
      }
      files.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      var count = files.length;
      for (final (file, stat) in files) {
        if (size <= maxBytes && count <= maxEntries) break;
        if (file.path == saved.path) continue;
        await file.delete();
        size -= stat.size;
        count--;
      }
    } on Exception {
      /* Storage full, unavailable or reclaimed: keep the in-memory result. */
    } finally {
      if (temp != null) {
        try {
          await temp.delete();
        } on FileSystemException {
          /* Already gone. */
        }
      }
    }
  });

  static TimedLyrics? _restore(Map entry) {
    final rows = entry['lines'];
    if (rows is! List || rows.length > 1500 || entry['instrumental'] is! bool) {
      return null;
    }
    if (entry['instrumental'] == true) {
      return rows.isEmpty ? TimedLyrics.instrumental() : null;
    }
    if (rows.isEmpty) return TimedLyrics.noLyrics();
    final result = <LyricLine>[];
    var wordsLeft = 8192, previous = -1;
    for (final row in rows) {
      if (row case [
        final int ms,
        final String text,
        final String? trans,
        final String? roma,
        final List words,
      ]) {
        if (ms <= previous ||
            ms > 86400000 ||
            text.isEmpty ||
            text.length > 4096 ||
            (trans?.length ?? 0) > 4096 ||
            (roma?.length ?? 0) > 4096 ||
            words.length > 256 ||
            words.length > wordsLeft) {
          return null;
        }
        previous = ms;
        wordsLeft -= words.length;
        final parts = <LyricWord>[];
        var last = ms;
        for (final w in words) {
          if (w case [final int at, final int end, final String part]) {
            if (at < last ||
                end < at ||
                end > 86400000 ||
                part.isEmpty ||
                part.length > 4096) {
              return null;
            }
            parts.add(LyricWord(at, end, part));
            last = at;
          } else {
            return null;
          }
        }
        if (parts.isNotEmpty &&
            parts.map((w) => w.text).join().trim() != text) {
          return null;
        }
        result.add(
          LyricLine(
            ms,
            text,
            words: parts,
            translation: trans,
            romanization: roma,
          ),
        );
      } else {
        return null;
      }
    }
    return TimedLyrics(result);
  }
}
