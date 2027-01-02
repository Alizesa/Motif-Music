import '../domain/online_error.dart';
import 'qq_rpc_error.dart';
import '../domain/playback_source.dart';
import 'auth/qq_credential.dart';
import 'qq_response_parser.dart';
import 'qq_track.dart';

const qqCredentialExpiredCodes = {301, 401, 1000, 104400, 104401};
const qqBusinessRateLimitCodes = {429, 100001, 104604};
const qqVerificationCodes = {2001, 20276, 104009};
const qqBlockingVkeyCodes = {
  403,
  ...qqCredentialExpiredCodes,
  ...qqBusinessRateLimitCodes,
  ...qqVerificationCodes,
};

Map<String, Object?> qqWebComm([QqCredential? credential]) => {
  'ct': 24,
  'cv': 4747474,
  'format': 'json',
  'inCharset': 'utf-8',
  'outCharset': 'utf-8',
  'notice': 0,
  'platform': 'yqq.json',
  'needNewCode': 1,
  'uin': credential?.accountId ?? '0',
};

String qqSearchQuery(String query, {required int page, required int pageSize}) {
  final text = query.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (text.isEmpty ||
      text.length > 200 ||
      page < 1 ||
      page > 100 ||
      pageSize < 1 ||
      pageSize > 30) {
    throw ArgumentError('Invalid search parameters');
  }
  return text;
}

(String, String) _qualitySpec(OnlineQuality quality) => switch (quality) {
  OnlineQuality.standard => ('M500', 'mp3'),
  OnlineQuality.high => ('M800', 'mp3'),
  OnlineQuality.lossless => ('F000', 'flac'),
  OnlineQuality.hiRes => ('RS01', 'flac'),
};

List<String> qqPlaybackFilenames(QqTrack track, OnlineQuality quality) {
  final (prefix, extension) = _qualitySpec(quality);
  final mid = track.mediaMid ?? track.mid;
  final single = '$prefix$mid.$extension',
      doubleMid = '$prefix$mid$mid.$extension';
  return track.mediaMid == null ? [doubleMid, single] : [single, doubleMid];
}

Map<String, Object?> qqPlaybackParameters(
  QqTrack track,
  OnlineQuality quality, {
  required String guid,
  required String accountId,
  bool web = false,
}) {
  final files = qqPlaybackFilenames(track, quality);
  return {
    'guid': guid,
    'songmid': List.filled(files.length, track.mid),
    'songtype': List.filled(files.length, track.songType),
    'uin': accountId,
    'loginflag': 1,
    'platform': web ? '20' : '23',
    'filename': files,
    if (!web) ...{
      'h5queryversion': 1,
      'nettype': '',
      'cms': 0,
      'firstlogin': 1,
      'newver': 1,
      'nohash': 0,
      'quality': _qualitySpec(quality).$1,
    },
  };
}

Uri? _qqStreamUri(Object? value) {
  if (value is! String) return null;
  final text = value.trim();
  final uri = parsePlaybackUri(text.startsWith('//') ? 'https:$text' : text);
  return uri?.scheme == 'http'
      ? uri!.replace(scheme: 'https', port: uri.port == 80 ? 443 : uri.port)
      : uri;
}

enum QqTicketChannel { app, web }

enum QqTicketIssue { empty, differentFile, invalidRow, alreadyChecked }

final class QqTicketFailure extends OnlineException {
  const QqTicketFailure(this.issue)
    : super(
        issue == QqTicketIssue.invalidRow
            ? OnlineErrorKind.malformedResponse
            : OnlineErrorKind.unavailable,
      );
  final QqTicketIssue issue;
  @override
  bool get cacheFailure => issue == QqTicketIssue.invalidRow;
  @override
  String toString() => switch (issue) {
    QqTicketIssue.empty => 'QQ 音乐未返回该曲所选音质的播放地址。',
    QqTicketIssue.differentFile => 'QQ 音乐未返回与本曲及所选音质匹配的文件。',
    QqTicketIssue.invalidRow => 'QQ 音乐返回的播放条目不完整。',
    QqTicketIssue.alreadyChecked => 'QQ 音乐只返回了本轮已检查的播放地址。',
  };
}

/// Keep signed URLs exactly as issued. In particular, don't transplant a query
/// from an absolute URL onto a different CDN. Include wifi and later replies
/// before filling the remaining places with alternate bases.
List<Uri> qqPlaybackCandidates(
  Map<String, Object?> data,
  QqTrack track,
  OnlineQuality quality, {
  bool Function(Uri)? isRejected,
}) {
  final entries = data['midurlinfo'];
  if (entries is! List) throw const QqTicketFailure(QqTicketIssue.invalidRow);
  final names = qqPlaybackFilenames(track, quality);
  final bases = (data['sip'] is List ? data['sip'] as List : const [])
      .take(10)
      .map(_qqStreamUri)
      .whereType<Uri>()
      .toList();
  final groups = <List<Uri>>[];
  var wrong = false, invalid = false;
  int? refusal;
  for (final row in entries.take(10)) {
    if (row is! Map<String, Object?>) {
      invalid = true;
      continue;
    }
    if (row['songmid'] != null && row['songmid'] != track.mid) {
      wrong = true;
      continue;
    }
    final result = qqInt(row['result']);
    // A successful ticket can omit the item result. Only accept that shape
    // with an explicit matching song MID; the normal exact-file and media
    // checks below are still mandatory. Never default an invalid code to 0.
    if (result != 0 &&
        (row.containsKey('result') || row['songmid'] != track.mid)) {
      if (result == null) {
        invalid = true;
      } else {
        refusal ??= result;
      }
      continue;
    }
    for (final field in ['purl', 'wifiurl']) {
      final value = qqText(row[field]);
      if (value == null) continue;
      final path = Uri.tryParse(
        value.startsWith('//') ? 'https:$value' : value,
      );
      if (path == null || !names.contains(path.pathSegments.lastOrNull)) {
        wrong = true;
        continue;
      }
      final candidates = path.hasScheme
          ? [?_qqStreamUri(value)]
          : [
              for (final base in bases)
                ?_qqStreamUri(base.resolveUri(path).toString()),
            ];
      if (candidates.isEmpty) {
        invalid = true;
      } else {
        groups.add(candidates);
      }
    }
  }
  // LX tries ordinary addresses first. A src parameter is only a hint.
  // Exclude previously checked URLs before applying the per-ticket cap.
  // A Web ticket can repeat all six App addresses before its first new one.
  final marked = <Uri>{};
  final urls = <Uri>{};
  final src = RegExp(r'(?:^|&)src=', caseSensitive: false);
  for (var i = 0; i < 10; i++) {
    for (final group in groups) {
      if (i >= group.length) continue;
      final url = group[i];
      if (isRejected?.call(url) == true) continue;
      if (src.hasMatch(url.query)) {
        marked.add(url);
        continue;
      }
      urls.add(url);
      if (urls.length == 6) return List.unmodifiable(urls);
    }
  }
  urls.addAll(marked.take(6 - urls.length));
  if (urls.isNotEmpty) return List.unmodifiable(urls);
  if (groups.isNotEmpty) {
    throw const QqTicketFailure(QqTicketIssue.alreadyChecked);
  }
  if (refusal != null) {
    throw QqRpcException(
      OnlineErrorKind.operationRejected,
      level: QqRpcLevel.item,
      apiCode: refusal,
    );
  }
  throw QqTicketFailure(
    invalid
        ? QqTicketIssue.invalidRow
        : wrong
        ? QqTicketIssue.differentFile
        : QqTicketIssue.empty,
  );
}
