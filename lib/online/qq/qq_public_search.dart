// SPDX-License-Identifier: Apache-2.0
// Public request checksum adapted from LX Music Desktop (lyswhut),
// src/renderer/utils/musicSdk/tx/utils/crypto.js. Modified for Dart and
// restricted to public catalog reads. See licenses/lx-music-qq-search/LICENSE.

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../../audio/controlled_pcm.dart';
import '../network/qq_http_transport.dart';
import 'qq_catalog_collection.dart';
import 'qq_catalog_item.dart';

const qqPublicSearchModule = 'music.search.SearchCgiService';
const _anonymousProfile = {
  '_channelid': '0',
  '_os_version': '6.2.9200-2',
  'ct': '19',
  'cv': '2151',
  'guid': '1F70E520B2EAA7D25E11760783C53CA9',
  'patch': '118',
  'psrf_access_token_expiresAt': 0,
  'psrf_qqaccess_token': '',
  'psrf_qqopenid': '',
  'psrf_qqunionid': '',
  'tmeAppID': 'qqmusic',
  'tmeLoginType': 0,
  'uin': '0',
  'wid': '7223299733393904640',
};

final _random = Random.secure();

String newQqSearchId() => [
  for (var i = 0; i < 32; i++) '0123456789ABCDEF'[_random.nextInt(16)],
  _random.nextInt(100000).toString().padLeft(5, '0'),
].join();

QqHttpRequest qqPublicSearchRequest(
  String query,
  int page,
  int pageSize, {
  required String searchId,
  QqSearchKind kind = QqSearchKind.song,
  PcmCancellation? cancellation,
}) {
  return _publicPost('musics.fcg', qqPublicSearchModule, (
    module: qqPublicSearchModule,
    method: 'DoSearchForQQMusicDesktop',
    params: {
      'grp': 1,
      'num_per_page': pageSize,
      'page_num': page,
      'query': query,
      'remoteplace': 'txt.newclient.top',
      'search_type': kind.wireType,
      'searchid': searchId,
    },
  ), cancellation: cancellation);
}

QqHttpRequest qqPublicAlbumTracksRequest(
  QqCatalogItem album, {
  required int offset,
  required int size,
  required PcmCancellation cancellation,
}) {
  if (album.kind != QqSearchKind.album) {
    throw ArgumentError('Expected a public album');
  }
  return _publicPost(
    'musicu.fcg',
    'req_0',
    qqCollectionRpc(album, offset: offset, size: size),
    cancellation: cancellation,
  );
}

QqHttpRequest _publicPost(
  String endpoint,
  String slot,
  QqCollectionRpc rpc, {
  PcmCancellation? cancellation,
}) {
  // The wire body and its public checksum must describe the same immutable values.
  final body = Map<String, Object?>.unmodifiable({
    'comm': _anonymousProfile,
    slot: Map<String, Object?>.unmodifiable({
      'module': rpc.module,
      'method': rpc.method,
      'param': Map<String, Object?>.unmodifiable(rpc.params),
    }),
  });
  return QqHttpRequest(
    uri: Uri.https('u.y.qq.com', '/cgi-bin/$endpoint', {
      'sign': _checksum(jsonEncode(body)),
    }),
    userAgent: 'QQMusic 14090508(android 12)',
    jsonBody: body,
    cancellation: cancellation,
  );
}

String _checksum(String payload) {
  // The public endpoint takes a deterministic payload checksum, not an
  // account signature: no keys, cookies, tokens or login state are used.
  final digest = sha1.convert(utf8.encode(payload));
  final hex = digest.toString();
  // LX's JS joins the out-of-bounds character at index 40 as an empty string.
  const prefix = [23, 14, 6, 36, 16, 7, 19];
  const suffix = [16, 1, 32, 12, 19, 27, 8, 5];
  const mask = [
    89,
    39,
    179,
    150,
    218,
    82,
    58,
    252,
    177,
    52,
    186,
    123,
    120,
    64,
    242,
    133,
    143,
    161,
    121,
    179,
  ];
  final core = base64Encode([
    for (var i = 0; i < mask.length; i++) digest.bytes[i] ^ mask[i],
  ]).replaceAll(RegExp(r'[/+=]'), '');
  return [
    'zzc',
    for (final i in prefix) hex[i],
    core,
    for (final i in suffix) hex[i],
  ].join().toLowerCase();
}
