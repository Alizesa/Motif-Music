part of 'lx_audio_media.dart';

// Some CDNs cap an open-ended Range. Join only adjacent 206 segments of one
// strongly validated representation. Synthesize the logical length only after
// enforcing all the same envelope checks on the original segment.
final class _SegmentedTransport implements FixtureRangeTransport {
  _SegmentedTransport(this.origin, this.inspection);
  final FixtureRangeTransport origin;
  final LxMediaInspection? inspection;
  @override
  Future<FixtureRangeResponse> open(
    int offset,
    String? validator,
    PcmCancellation scope,
  ) async {
    final r = await origin.open(offset, validator, scope);
    if (r.status != 206) return r;
    final range = r.headers['content-range'];
    final m = range?.length == 1
        ? RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(range!.single)
        : null;
    final end = int.tryParse(m?[2] ?? ''), total = int.tryParse(m?[3] ?? '');
    if (end == null || total == null || end + 1 >= total) return r;
    try {
      // Keep the opening response visible in diagnostics even when a tail
      // probe later also needs several ranges.
      final e = _segment(
        r,
        offset,
        total,
        validator,
        offset == 0 ? inspection : null,
      );
      final body = _Segments(
        origin,
        r.body,
        offset,
        e.end,
        total,
        e.tag,
        _type(r),
        scope,
      );
      return FixtureRangeResponse(
        status: 206,
        headers: {
          ...r.headers,
          'content-length': ['${total - offset}'],
          'content-range': ['bytes $offset-${total - 1}/$total'],
        },
        body: body,
      );
    } catch (_) {
      r.body.close();
      rethrow;
    }
  }
}

({int end, String tag}) _segment(
  FixtureRangeResponse r,
  int offset,
  int total,
  String? validator,
  LxMediaInspection? inspection,
) {
  if (r.status != 206) {
    _requireMediaStatus(r.status, checked: true);
    throw _rangeError;
  }
  final ranges = r.headers['content-range'];
  final m = ranges?.length == 1
      ? RegExp(r'^bytes (\d+)-(\d+)/(\d+)$').firstMatch(ranges!.single)
      : null;
  final end = int.tryParse(m?[2] ?? '') ?? -1;
  final n = end - offset + 1;
  inspection
    ?..stage = LxMediaProbeStage.contentRange
    ..contentLength = int.tryParse(
      r.headers['content-length']?.firstOrNull ?? '',
    )
    ..rangeStart = int.tryParse(m?[1] ?? '')
    ..rangeEnd = end
    ..rangeTotal = total;
  if (int.tryParse(m?[1] ?? '') != offset ||
      int.tryParse(m?[3] ?? '') != total ||
      total > _maximumMediaBytes ||
      n <= 0 ||
      end >= total ||
      (end + 1 < total && n < 16384)) {
    throw _rangeError;
  }
  // Validate encoding, declared length, MIME and validator using the original
  // segment length. Do not let a synthetic header repair a malformed length.
  final e = _envelope(
    FixtureRangeResponse(
      status: 206,
      headers: {
        ...r.headers,
        'content-range': ['bytes $offset-$end/${end + 1}'],
      },
      body: r.body,
    ),
    offset,
  );
  final tag = e.tag;
  if (tag == null || validator != null && tag != validator) throw _rangeError;
  return (end: end + 1, tag: tag);
}

final class _Segments implements ControlledPcmRead {
  _Segments(
    this.origin,
    this.body,
    this.pos,
    this.end,
    this.total,
    this.tag,
    this.type,
    PcmCancellation opening,
  ) {
    opening.check();
  }
  final FixtureRangeTransport origin;
  ControlledPcmRead body;
  int pos, end;
  final int total;
  final String tag;
  final LxDeclaredMediaType type;
  final work = PcmCancellation();
  @override
  Future<Uint8List> read(int maximum) async {
    work.check();
    if (maximum <= 0) throw _rangeError;
    if (pos == total) return Uint8List(0);
    if (pos == end) {
      body.close();
      final r = await work.until(
        origin.open(pos, tag, work),
        discard: (late) => late.body.close(),
      );
      try {
        end = _segment(r, pos, total, tag, null).end;
        if (_type(r) != type) throw _rangeError;
        body = r.body;
      } catch (_) {
        r.body.close();
        rethrow;
      }
    }
    final n = maximum.clamp(1, end - pos);
    final bytes = await work.until(body.read(n));
    if (bytes.isEmpty || bytes.length > n) throw _rangeError;
    pos += bytes.length;
    return bytes;
  }

  @override
  void close() {
    work.cancel();
    body.close();
  }
}

LxDeclaredMediaType _type(FixtureRangeResponse r) => lxDeclaredMediaType(
  r.headers['content-type']?.firstOrNull?.split(';').first.trim().toLowerCase(),
);
