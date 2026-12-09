import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/controlled_pcm.dart';
import 'package:motif/lyrics/lyric_disk_cache.dart';
import 'package:motif/lyrics/timed_lyrics.dart';
import 'package:motif/online/domain/online_error.dart';
import 'package:motif/online/qq/qq_lyric_source.dart';
import 'package:motif/online/qq/qq_track.dart';

import '../support/library_fixtures.dart';

void main() {
  late Directory dir;
  late DateTime time;
  late int reads;
  late Map<String, Object?> body, web;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('motif-lyric-cache-');
    time = DateTime.utc(2026, 12);
    reads = 0;
    body = {
      'lyric': '[100,500]first(100,100) second(200,400)',
      'trans': '[00:00.10]translation',
      'roma': '[00:00.10]reading',
      'cookie': 'should-not-be-stored',
    };
    web = {'lyric': ''};
  });
  tearDown(() => deleteTestDirectory(dir));
  QqTrack track(String mid, {int? id, int type = 0}) => QqTrack(
    mid: mid,
    songId: id,
    songType: type,
    title: 'not a key',
    artists: [],
    album: '',
  );
  LyricDiskCache store({int count = 256, int bytes = 16 * 1024 * 1024}) =>
      LyricDiskCache(() async => dir, maxEntries: count, maxBytes: bytes);
  QqLyricSource client({LyricDiskCache? disk}) => QqLyricSource(
    (_, module) async {
      reads++;
      return module == null ? web : body;
    },
    () => time,
    disk: disk ?? store(),
  );
  Future<TimedLyrics> load(QqLyricSource source, QqTrack song) =>
      source.load(song, PcmCancellation());
  Future<List<File>> files() async =>
      (await dir
              .list(recursive: true, followLinks: false)
              .where((f) => f is File && f.path.endsWith('.json'))
              .toList())
          .cast<File>();
  test('malformed nonempty fallback is not cached as silence, while an explicit no-lyrics notice needs no fallback', () async {
    final source = client();
    body = {};
    web = {'lyric': 'not a valid lyric response'};
    await expectLater(
      load(source, track('same')),
      throwsA(
        isA<OnlineException>().having(
          (e) => e.kind,
          'kind',
          OnlineErrorKind.malformedResponse,
        ),
      ),
    );
    expect(await files(), isEmpty);
    body = {'lyric': '[00:00]暂无歌词'};
    expect((await load(source, track('same'))).notice, LyricNotice.noLyrics);
    expect(reads, 3);
    expect((await load(client(), track('same'))).notice, LyricNotice.noLyrics);
    expect(reads, 3);
  });
  test('the byte cap evicts completed entries and housekeeping touches only stale owned temporary files', () async {
    await load(client(), track('A'));
    final saved = (await files()).single;
    final disk = store(bytes: await saved.length() + 8);
    final folder = saved.parent;
    final stale = File.fromUri(folder.uri.resolve('${'a' * 64}.2.3.tmp'));
    final unrelated = File.fromUri(folder.uri.resolve('leave-this.tmp'));
    await stale.writeAsString('x');
    await unrelated.writeAsString('x');
    await stale.setLastModified(time.subtract(const Duration(days: 2)));
    time = time.add(const Duration(minutes: 1));
    await load(client(disk: disk), track('B'));
    expect(await files(), hasLength(1));
    expect(await saved.exists(), isFalse);
    expect(await stale.exists(), isFalse);
    expect(await unrelated.exists(), isTrue);
  });
  test('concurrent views share a catalog fetch; cancelling one does not retire the other', () async {
    final started = Completer<PcmCancellation>(),
        answer = Completer<Map<String, Object?>>();
    final source = QqLyricSource((r, _) {
      reads++;
      started.complete(r.cancellation!);
      return answer.future;
    }, () => time);
    final leaving = PcmCancellation();
    final old = expectLater(
      source.load(track('A'), leaving),
      throwsA(isA<PcmCancelled>()),
    );
    final work = await started.future;
    final other = load(source, track('A', id: 123));
    leaving.cancel();
    await old;
    expect(work.cancelled, isFalse);
    answer.complete(body);
    final doc = await other;
    expect(doc.hasWordTiming, isTrue);
    expect(await load(source, track('A')), same(doc));
    expect(reads, 1);
  });
  test('word lyrics survive restart, optional ID hydration and offline revisits; expiry is from fetch, not last read', () async {
    final first = client();
    final doc = await load(first, track('A'));
    expect(reads, 1);
    time = time.add(const Duration(hours: 2));
    expect(await load(first, track('A', id: 123)), same(doc));
    final saved = await (await files()).single.readAsString();
    expect(saved, isNot(contains('should-not-be-stored')));
    expect(saved, isNot(contains('not a key')));
    time = time.add(const Duration(days: 29));
    final again = await load(client(), track('A', id: 123));
    expect(again.lines.single.words.last.endMs, 600);
    expect(again.lines.single.translation, 'translation');
    expect(again.lines.single.romanization, 'reading');
    expect(reads, 1);
    time = time.add(const Duration(days: 1));
    body = {'lyric': '[00:01]updated'};
    expect((await load(client(), track('A'))).lines.single.text, 'updated');
    expect(reads, 2);
    await load(client(), track('A', type: 1));
    expect(reads, 3);
  });
  test('instrumental is confirmed without a web fallback; missing lyrics have a shorter cache and can recover', () async {
    body = {'lyric': '[99:00.00]纯音乐，请欣赏'};
    expect((await load(client(), track('instrumental'))).instrumental, isTrue);
    expect(reads, 1);
    body = {};
    expect((await load(client(), track('empty'))).lines, isEmpty);
    expect(reads, 3);
    body = {'lyric': '[00:01]now available'};
    time = time.add(const Duration(hours: 5));
    expect((await load(client(), track('empty'))).instrumental, isFalse);
    expect(reads, 3);
    time = time.add(const Duration(hours: 2));
    expect(
      (await load(client(), track('empty'))).lines.single.text,
      'now available',
    );
    expect(reads, 4);
    time = time.add(const Duration(days: 20));
    expect((await load(client(), track('instrumental'))).instrumental, isTrue);
    expect(reads, 4);
  });
  test('valid fallback LRC lives seven days, is not fetched on reopen, and has no invented words', () async {
    body = {};
    web = {'lyric': '[00:03.0]LRC'};
    await load(client(), track('fallback'));
    expect(reads, 2);
    time = time.add(const Duration(days: 6));
    expect((await load(client(), track('fallback'))).hasWordTiming, isFalse);
    expect(reads, 2);
    time = time.add(const Duration(days: 1));
    await load(client(), track('fallback'));
    expect(reads, 4);
  });
  test('bounded disk eviction retains recently used files; corrupt, mismatched and oversize records are misses', () async {
    final disk = store(count: 2);
    final source = client(disk: disk);
    await load(source, track('A'));
    time = time.add(const Duration(minutes: 1));
    await load(source, track('B'));
    time = time.add(const Duration(minutes: 1));
    await load(client(disk: disk), track('A'));
    time = time.add(const Duration(minutes: 1));
    await load(source, track('C'));
    expect(await files(), hasLength(2));
    await load(client(disk: disk), track('A'));
    expect(reads, 3);
    await load(client(disk: disk), track('B'));
    expect(reads, 4);
    for (final f in await files()) {
      final entry = jsonDecode(await f.readAsString()) as Map;
      entry['id'] = 'not-this-song';
      await f.writeAsString(jsonEncode(entry));
    }
    await load(client(disk: disk), track('B'));
    expect(reads, 5);
    for (final f in await files()) {
      await f.writeAsString('bad json');
    }
    await load(client(disk: disk), track('B'));
    expect(reads, 6);
    for (final f in await files()) {
      await f.writeAsString('x' * (1024 * 1024 + 1));
    }
    await load(client(disk: disk), track('B'));
    expect(reads, 7);
    final tiny = store(bytes: 10);
    await load(client(disk: tiny), track('tooLarge'));
    await load(client(disk: tiny), track('tooLarge'));
    expect(reads, 9);
  });
  test('a failed or cancelled read is never cached as silence; storage failure leaves good lyrics usable', () async {
    final disk = store(),
        stalled = Completer<Map<String, Object?>>(),
        started = Completer<void>(),
        owner = PcmCancellation();
    final failing = QqLyricSource(
      (_, _) async => throw const OnlineException(OnlineErrorKind.rateLimited),
      () => time,
      disk: disk,
    );
    await expectLater(
      load(failing, track('x')),
      throwsA(isA<OnlineException>()),
    );
    final source = QqLyricSource(
      (_, _) {
        started.complete();
        return stalled.future;
      },
      () => time,
      disk: disk,
    );
    final waiting = expectLater(
      source.load(track('x'), owner),
      throwsA(isA<PcmCancelled>()),
    );
    await started.future;
    owner.cancel();
    stalled.complete(body);
    await waiting;
    expect(await files(), isEmpty);
    final broken = LyricDiskCache(
      () async => throw const FileSystemException('not writable'),
    );
    final usable = client(disk: broken);
    expect((await load(usable, track('x'))).hasWordTiming, isTrue);
    await load(usable, track('x'));
    expect(reads, 1);
  });
}
