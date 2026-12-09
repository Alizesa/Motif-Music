import 'dart:async';
import 'dart:convert';

import '../../audio/controlled_pcm.dart';
import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import '../network/qq_account_transport.dart';
import '../network/request_coordinator.dart';
import 'auth/qq_auth_client.dart';
import 'auth/qq_auth_error.dart';
import 'auth/qq_credential.dart';
import 'auth/qq_login_protocol.dart';
import 'auth/qq_session_manager.dart';
import 'qq_catalog_collection.dart';
import 'qq_catalog_item.dart';
import 'qq_home_models.dart';
import 'qq_home_parser.dart';
import 'qq_request_protocol.dart';
import 'qq_response_parser.dart';
import 'qq_track.dart';

enum _Comm { playback, personalized, album, playlist, search, web, signedApp }

enum _ResponseShape { standard, feed, radio, recentPlaylists }

enum _RpcLevel {
  root('顶层'),
  module('模块'),
  payload('数据'),
  item('条目');

  const _RpcLevel(this.label);
  final String label;
}

/// Authenticated QQ catalog/recommendation operations share one bounded queue.
/// A captured epoch owns every cache entry and every response publication.
class QqAccountApi {
  QqAccountApi({
    required this.sessions,
    QqAccountTransport? transport,
    RequestCoordinator? coordinator,
    this._renewClient,
    DateTime Function()? now,
  }) : _transport = transport ?? IoQqAccountTransport(),
       _coordinator = coordinator ?? RequestCoordinator(),
       _now = now ?? DateTime.now {
    _epoch = sessions.epoch;
    _subscription = sessions.changes.listen((_) {
      if (sessions.epoch != _epoch) {
        _epoch = sessions.epoch;
        _verifiedCookie = '';
        _coordinator.invalidate(
          reason: sessions.status == QqSessionStatus.expired
              ? OnlineErrorKind.sessionExpired
              : OnlineErrorKind.sessionChanged,
        );
      }
    });
  }
  final QqSessionManager sessions;
  final QqAccountTransport _transport;
  final RequestCoordinator _coordinator;
  final QqAuthClient? _renewClient;
  final DateTime Function() _now;
  late final StreamSubscription<QqSessionStatus> _subscription;
  late int _epoch;
  bool _closed = false;
  String _verifiedCookie = '';
  int _verificationSequence = 0;
  Future<void>? _renewing;
  int? _renewingEpoch;
  DateTime? _renewFailedAt;
  int? _renewFailedEpoch;
  QqVerify? verify;

  void _active(QqSessionSnapshot value) {
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    if (!sessions.isCurrent(value)) {
      throw const OnlineException(OnlineErrorKind.sessionChanged);
    }
  }

  Future<QqSessionSnapshot> _prepare() async {
    await sessions.initialize();
    var snapshot = sessions.snapshot;
    if (snapshot.credential == null) {
      throw const OnlineException(OnlineErrorKind.authenticationRequired);
    }
    final expires = snapshot.credential!.expiresAt;
    if (_renewClient != null &&
        expires != null &&
        expires.isBefore(_now().add(const Duration(minutes: 5)))) {
      final blocked =
          _renewFailedEpoch == snapshot.epoch &&
          _renewFailedAt != null &&
          _now().difference(_renewFailedAt!) < const Duration(minutes: 1);
      if (!blocked) {
        if (_renewing == null || _renewingEpoch != snapshot.epoch) {
          _renewingEpoch = snapshot.epoch;
          _renewing = Future<void>.microtask(() => _renew(snapshot));
        }
        await _renewing;
      }
      snapshot = sessions.snapshot;
    }
    if (snapshot.credential == null) {
      throw const OnlineException(OnlineErrorKind.sessionExpired);
    }
    _active(snapshot);
    return snapshot;
  }

  Future<void> _renew(QqSessionSnapshot previous) async {
    try {
      final credential = await _renewClient!.refresh(
        previous.credential!,
        sessions.deviceId,
        isActive: () => !_closed && sessions.isCurrent(previous),
      );
      if (sessions.isCurrent(previous)) {
        await sessions.renew(previous, credential);
      }
      _renewFailedEpoch = null;
      _renewFailedAt = null;
    } on QqAuthException catch (error) {
      if (sessions.isCurrent(previous)) {
        _renewFailedEpoch = previous.epoch;
        _renewFailedAt = _now();
        if ({
          QqAuthErrorKind.expired,
          QqAuthErrorKind.rejected,
          QqAuthErrorKind.disabled,
        }.contains(error.kind)) {
          await sessions.reject(previous);
        }
      }
    } finally {
      if (_renewingEpoch == previous.epoch) {
        _renewing = null;
        _renewingEpoch = null;
      }
    }
  }

  Future<Map<String, Object?>> _call(
    String key,
    String module,
    String method,
    Map<String, Object?> params, {
    String requestKey = 'req_0',
    _Comm comm = _Comm.playback,
    _ResponseShape shape = _ResponseShape.standard,
    Duration ttl = const Duration(minutes: 5),
    bool refresh = false,
    QqSessionSnapshot? captured,
    PcmCancellation? speculative,
    PcmCancellation? cancellation,
  }) async {
    final snapshot = captured ?? await _prepare();
    _active(snapshot);
    cancellation?.check();
    if (snapshot.credential == null) {
      throw const OnlineException(OnlineErrorKind.authenticationRequired);
    }
    final cacheKey = jsonEncode([
      snapshot.epoch,
      _verificationSequence,
      key,
      params,
    ]);
    Future<_RpcOutcome> send({String? cookie}) => _post(
      snapshot,
      module,
      method,
      params,
      requestKey,
      comm,
      shape,
      speculative: speculative,
      cancellation: cancellation,
      cookie: cookie,
    );
    final first = cancellation == null
        ? await _coordinator.run<_RpcOutcome>(
            cacheKey,
            ttl: ttl,
            refresh: refresh,
            speculative: speculative,
            request: send,
          )
        : await _coordinator.runTransient(
            cancellation: cancellation,
            request: send,
          );
    cancellation?.check();
    _active(snapshot);
    speculative?.check();
    if (first.challenge == null) return first.data!;
    // Keep the challenge available to actual playback, never open a dialog
    // or change the account from an idle speculation.
    if (speculative != null) {
      throw const OnlineException(OnlineErrorKind.operationRejected);
    }
    final verifier = verify;
    if (verifier == null) throw const OnlineException(OnlineErrorKind.rejected);
    final verification = verifier(first.challenge!);
    final result = await (cancellation?.until(verification) ?? verification);
    cancellation?.check();
    _active(snapshot);
    if (result == null) {
      throw const OnlineException(OnlineErrorKind.sessionChanged);
    }
    final cookie = mergeQqCookies(first.challenge!.cookie, result.cookie);
    if (accountIdFromCookies(qqCookieValues(cookie)) !=
        snapshot.credential!.accountId) {
      throw const OnlineException(OnlineErrorKind.rejected);
    }
    final verifiedKey = jsonEncode([
      snapshot.epoch,
      key,
      'verified',
      ++_verificationSequence,
    ]);
    final verified = cancellation == null
        ? await _coordinator.run<_RpcOutcome>(
            verifiedKey,
            ttl: Duration.zero,
            request: () => send(cookie: cookie),
          )
        : await _coordinator.runTransient(
            cancellation: cancellation,
            request: () => send(cookie: cookie),
          );
    cancellation?.check();
    _active(snapshot);
    if (verified.challenge != null) {
      throw const OnlineException(OnlineErrorKind.rejected);
    }
    _verifiedCookie = cookie;
    return verified.data!;
  }

  Future<_RpcOutcome> _post(
    QqSessionSnapshot snapshot,
    String module,
    String method,
    Map<String, Object?> params,
    String requestKey,
    _Comm comm,
    _ResponseShape shape, {
    String? cookie,
    PcmCancellation? speculative,
    PcmCancellation? cancellation,
  }) async {
    cancellation?.check();
    _active(snapshot);
    final credential = snapshot.credential!;
    final header = switch (comm) {
      _Comm.signedApp => {
        ...qqPlaybackComm(credential),
        'uin': credential.accountId,
      },
      _Comm.personalized || _Comm.album => qqPersonalizedComm(credential),
      _Comm.search => qqSearchComm(credential),
      _Comm.web => qqWebComm(credential),
      _Comm.playback || _Comm.playlist => qqPlaybackComm(credential),
    };
    final userAgent = switch (comm) {
      _Comm.personalized || _Comm.web => qqWebUserAgent,
      _Comm.search => qqSearchUserAgent,
      _Comm.album => qqBrowserUserAgent,
      _Comm.playlist => qqPlaylistUserAgent,
      _Comm.playback || _Comm.signedApp => qqMusicUserAgent,
    };
    if (comm == _Comm.playlist) {
      header['ct'] = 19;
      header['cv'] = 0;
      header.remove('v');
    }
    final sentCookie =
        cookie ?? mergeQqCookies(credential.cookie, _verifiedCookie);
    QqAccountResponse response;
    try {
      response = await _transport.send(
        QqAccountRequest(
          uri: Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg'),
          userAgent: userAgent,
          origin: switch (comm) {
            _Comm.web ||
            _Comm.personalized ||
            _Comm.signedApp => 'https://y.qq.com',
            _ => null,
          },
          cookie: sentCookie,
          cancellation: cancellation ?? speculative,
          jsonBody: {
            'comm': header,
            requestKey: {'module': module, 'method': method, 'param': params},
          },
        ),
      );
    } on QqAuthException catch (error) {
      throw OnlineException(
        error.kind == QqAuthErrorKind.rateLimited
            ? OnlineErrorKind.rateLimited
            : OnlineErrorKind.transport,
      );
    }
    cancellation?.check();
    speculative?.check();
    _active(snapshot);
    if (response.status == 429 || response.status == 503) {
      throw _QqRpcException(
        OnlineErrorKind.rateLimited,
        httpStatus: response.status,
      );
    }
    if (response.status == 401) {
      if (speculative == null) await sessions.reject(snapshot);
      throw const OnlineException(OnlineErrorKind.sessionExpired);
    }
    if (response.status == 403 ||
        response.status >= 300 && response.status < 400) {
      throw _QqRpcException(
        OnlineErrorKind.rejected,
        httpStatus: response.status,
      );
    }
    if (response.status != 200) {
      throw _QqRpcException(
        OnlineErrorKind.transport,
        httpStatus: response.status,
      );
    }
    Map<String, Object?> root;
    try {
      root = qqObject(jsonDecode(response.text));
    } on FormatException {
      throw const OnlineException(OnlineErrorKind.malformedResponse);
    }
    _active(snapshot);
    final merged = mergeQqCookies(sentCookie, response.cookie);
    final topFailure = await _businessFailure(
      root,
      snapshot,
      merged,
      _RpcLevel.root,
      speculative: speculative,
    );
    if (topFailure != null) return topFailure;
    final requested = root[requestKey];
    var sub = qqObject(
      shape == _ResponseShape.radio && requested is! Map<String, Object?>
          ? root['request']
          : requested,
    );
    Future<_RpcOutcome?> moduleFailure(Map<String, Object?> slot) =>
        _businessFailure(
          slot,
          snapshot,
          merged,
          _RpcLevel.module,
          speculative: speculative,
        );
    final subFailure = await moduleFailure(sub);
    if (subFailure != null) return subFailure;
    // Like MusicOne, fall back on the *data object*. Always check the named
    // slot's refusal first and validate the alternate slot before reading it.
    if (shape == _ResponseShape.radio &&
        identical(sub, requested) &&
        sub['data'] is! Map<String, Object?>) {
      if (root['request'] case final Map<String, Object?> alternate) {
        sub = alternate;
        final other = await moduleFailure(sub);
        if (other != null) return other;
      }
    }
    final data = qqObject(sub['data']);
    for (final field in [
      'code',
      'subcode',
      if (shape == _ResponseShape.feed) 'retcode',
    ]) {
      // For accounts with no history QQ can return payload -300 *and* an
      // explicit empty list. Never swallow a module failure or an unknown shape.
      if (shape == _ResponseShape.recentPlaylists &&
          field == 'code' &&
          qqInt(data[field]) == -300 &&
          qqRecentPlaylistEntries(data)?.isEmpty == true) {
        continue;
      }
      final failure = await _businessFailure(
        data,
        snapshot,
        merged,
        _RpcLevel.payload,
        speculative: speculative,
        field: field,
        optional: true,
      );
      if (failure != null) return failure;
    }
    if (module == 'music.vkey.GetVkey' && data['midurlinfo'] is List) {
      for (final item in (data['midurlinfo'] as List).take(10)) {
        if (item is! Map<String, Object?> ||
            !qqBlockingVkeyCodes.contains(qqInt(item['result']))) {
          continue;
        }
        final failure = await _businessFailure(
          item,
          snapshot,
          merged,
          _RpcLevel.item,
          speculative: speculative,
          field: 'result',
          verificationFallback: data,
        );
        if (failure != null) return failure;
      }
    }
    return _RpcOutcome.data(data);
  }

  Future<_RpcOutcome?> _businessFailure(
    Map<String, Object?> value,
    QqSessionSnapshot snapshot,
    String cookie,
    _RpcLevel level, {
    String field = 'code',
    bool optional = false,
    Map<String, Object?>? verificationFallback,
    PcmCancellation? speculative,
  }) async {
    final code = qqInt(value[field]);
    if (code == null) {
      if (optional) return null;
      throw const OnlineException(OnlineErrorKind.malformedResponse);
    }
    if (code == 0) return null;
    final challenge =
        qqRequestSecurityChallenge(value, cookie, code: code) ??
        (verificationFallback == null
            ? null
            : qqRequestSecurityChallenge(
                verificationFallback,
                cookie,
                code: code,
              ));
    if (challenge != null) return _RpcOutcome.challenge(challenge);
    if (qqCredentialExpiredCodes.contains(code)) {
      if (speculative == null) await sessions.reject(snapshot);
      throw const OnlineException(OnlineErrorKind.sessionExpired);
    }
    // This envelope represents a single operation. Only known throttling or
    // security blocks may stop unrelated requests in the shared queue.
    final kind = qqBusinessRateLimitCodes.contains(code)
        ? OnlineErrorKind.rateLimited
        : code == 403 || qqVerificationCodes.contains(code)
        ? OnlineErrorKind.rejected
        : OnlineErrorKind.operationRejected;
    throw _QqRpcException(kind, level: level, apiCode: code);
  }

  Future<QqSearchPage> search(
    String query, {
    int page = 1,
    int pageSize = 30,
    QqSearchKind kind = QqSearchKind.song,
  }) async {
    final text = qqSearchQuery(query, page: page, pageSize: pageSize);
    if (kind == QqSearchKind.singer && pageSize > 20) pageSize = 20;
    final data = await _call(
      'search:${kind.name}:$text:$page:$pageSize',
      'music.search.SearchCgiService',
      'DoSearchForQQMusicDesktop',
      qqSearchParameters(text, page, pageSize, kind: kind),
      // The desktop search RPC labels its response slot by the requested tab.
      requestKey: kind.name.toUpperCase(),
      comm: _Comm.search,
      ttl: const Duration(minutes: 10),
    );
    if (data['meta'] is Map &&
        (qqInt((data['meta'] as Map)['is_filter']) ?? 0) < 0) {
      throw const OnlineException(OnlineErrorKind.rejected);
    }
    return parseQqSearchPage(data, page, pageSize, kind: kind);
  }

  Future<List<QqTrack>> daily({bool refresh = false}) async {
    final snapshot = await _prepare();
    final credential = snapshot.credential!;
    final data = await _call(
      'daily',
      'music.srfDissInfo.DissInfo',
      'CgiGetDiss',
      {
        'new_format': 1,
        'enc_host_uin':
            qqText(credential.values['encryptUin']) ??
            qqText(credential.values['encrypt_uin']) ??
            credential.accountId,
        'dirid': 202,
        'onlysonglist': 1,
        'optype': 0,
        'orderlist': 0,
        'guid': qqStableGuid(sessions.deviceId),
        'is_mobile': 1,
        'local_time': _now().millisecondsSinceEpoch ~/ 1000,
        'update_rtime': 0,
      },
      captured: snapshot,
      refresh: refresh,
    );
    return parseQqTrackList(data['songlist'], limit: 30);
  }

  /// One MusicOne-compatible signed radio page. `num` is a request, not
  /// a guarantee of how many rows the service will return.
  Future<List<QqTrack>> radio({
    QqSessionSnapshot? session,
    PcmCancellation? cancellation,
  }) async {
    final data = await _call(
      'radio',
      'music.radioProxy.MbTrackRadioSvr',
      'get_radio_track',
      {
        'id': 99,
        'num': qqRadioBatchSize,
        'from': 0,
        'scene': 0,
        'song_ids': <int>[],
      },
      requestKey: 'songlist',
      comm: _Comm.personalized,
      shape: _ResponseShape.radio,
      captured: session,
      cancellation: cancellation ?? PcmCancellation(),
    );
    return parseQqRadioTracks(data);
  }

  /// Like the QQ pack's QqRadioRepository: at most four sequential draws for
  /// one batch. Keep seen identities local; the wire `song_ids` stays empty.
  Future<List<QqTrack>> radioBatch({
    required QqSessionSnapshot session,
    required PcmCancellation cancellation,
    Set<String> existingMids = const {},
  }) async {
    final tracks = <String, QqTrack>{};
    for (
      var round = 0;
      round < 4 && tracks.length < qqRadioBatchSize;
      round++
    ) {
      cancellation.check();
      _active(session);
      final page = await radio(session: session, cancellation: cancellation);
      cancellation.check();
      _active(session);
      if (page.isEmpty) break;
      for (final track in page) {
        if (!existingMids.contains(track.mid)) {
          tracks.putIfAbsent(track.mid, () => track);
        }
        if (tracks.length == qqRadioBatchSize) break;
      }
    }
    return List.unmodifiable(tracks.values);
  }

  /// Heart Radar is a fixed playlist in the account's recent playlists, not
  /// the changing TrackRelation radio stream. Never substitute a different list.
  Future<List<QqTrack>> heartRadar({
    required QqSessionSnapshot session,
    required PcmCancellation cancellation,
  }) async {
    final recent = await _call(
      'recent-radar',
      'music.musicasset.PlayRecentlyRead',
      'GetPlayRecentlyInfo',
      {'type': 4, 'updateTime': 0, 'requestCnt': qqRecentPlaylistLimit},
      comm: _Comm.signedApp,
      shape: _ResponseShape.recentPlaylists,
      captured: session,
      cancellation: cancellation,
    );
    cancellation.check();
    _active(session);
    final target = findQqHeartRadarPlaylist(recent);
    if (target == null) return const [];
    final tracks = <String, QqTrack>{};
    for (var offset = 0; offset < qqHeartRadarLimit;) {
      final page = await _playlistPage(
        dissId: target.dissId,
        dirId: target.dirId,
        offset: offset,
        size: qqHeartRadarLimit - offset,
        comm: _Comm.signedApp,
        session: session,
        cancellation: cancellation,
      );
      cancellation.check();
      _active(session);
      final before = tracks.length;
      for (final track in page.tracks) {
        tracks.putIfAbsent(track.mid, () => track);
      }
      if (!page.hasMore || tracks.length == before) break;
      offset = page.nextOffset;
    }
    return List.unmodifiable(tracks.values);
  }

  Future<QqHomeFeed> homeFeed({
    QqHomeFeed? previous,
    PcmCancellation? cancellation,
    bool refresh = false,
  }) async {
    final page = (previous?.page ?? 0) + 1;
    if (page > QqHomeFeed.maxPages) throw ArgumentError('Invalid feed page');
    final now = _now();
    final data = await _call(
      'feed:$page',
      'music.recommend.RecommendFeed',
      'get_recommend_feed',
      {
        'direction': page == 1 ? 0 : 1,
        'page': page,
        's_num': previous?.shelfCount ?? 0,
        'client_time': now.millisecondsSinceEpoch ~/ 1000,
        'v_cache': previous?.shelfIds ?? <String>[],
        if (page > 1) 'v_uniq': previous?.uniqueKeys ?? <String>[],
        'ext': {
          'bluetooth': '0',
          'has_login': '1',
          'no_need_sound_quality': '1',
          'ifRadarBlock': '0',
          'nopack_people': '0',
          'auto_folding_time': '0',
          'first_req_time': page == 1 ? '1' : '0',
          'is_20_style': '1',
          'client_time_zone': _feedTimeZone(now),
        },
      },
      shape: _ResponseShape.feed,
      cancellation: cancellation,
      refresh: refresh,
    );
    return parseQqHomeFeed(data, page: page, previous: previous);
  }

  // Dart may expose an OS abbreviation rather than an IANA zone. In that
  // case send a valid GMT offset instead of guessing the user's location.
  static String _feedTimeZone(DateTime now) {
    if (now.isUtc) return 'UTC';
    final name = now.timeZoneName;
    if (name.contains('/')) return name;
    final minutes = now.timeZoneOffset.inMinutes;
    if (minutes == 0) return 'GMT';
    final h = (minutes.abs() ~/ 60).toString().padLeft(2, '0');
    final m = (minutes.abs() % 60).toString().padLeft(2, '0');
    return 'GMT${minutes < 0 ? '-' : '+'}$h:$m';
  }

  Future<QqPlaylistPage> playlistPage(
    QqPlaylist playlist, {
    int offset = 0,
    int size = 50,
  }) async {
    final id = int.tryParse(playlist.id) ?? 0;
    if (id <= 0 || offset < 0 || offset > 10000 || size < 1 || size > 100) {
      throw ArgumentError('Invalid playlist page');
    }
    return _playlistPage(
      dissId: id,
      dirId: 0,
      offset: offset,
      size: size,
      comm: _Comm.playlist,
    );
  }

  Future<QqPlaylistPage> _playlistPage({
    required int dissId,
    required int dirId,
    required int offset,
    required int size,
    required _Comm comm,
    QqSessionSnapshot? session,
    PcmCancellation? cancellation,
  }) async {
    final data = await _call(
      'playlist:$dissId:$dirId:$offset:$size',
      'music.srfDissInfo.DissInfo',
      'CgiGetDiss',
      qqDissParameters(dissId, dirId, offset, size),
      requestKey: 'playlist',
      comm: comm,
      captured: session,
      cancellation: cancellation,
    );
    return parseQqPlaylistPage(data, offset: offset, size: size);
  }

  Future<QqPlaylistPage> collectionTracks(
    QqCatalogItem item, {
    required int offset,
    required int size,
    required PcmCancellation cancellation,
  }) async {
    final rpc = qqCollectionRpc(item, offset: offset, size: size);
    // Signed album listings have their own envelope and disc/track order.
    // They are catalog reads, not playback tickets. Keep the same account if
    // QQ rejects them; do not reissue a denied request through the guest client.
    final (slot, profile) = switch (item.kind) {
      QqSearchKind.album => ('album', _Comm.album),
      QqSearchKind.playlist => ('playlist', _Comm.playlist),
      QqSearchKind.singer => ('req_0', _Comm.signedApp),
      QqSearchKind.song => throw ArgumentError('A song is not a collection'),
    };
    final data = await _call(
      'collection:${item.kind.name}:${item.id}:$offset',
      rpc.module,
      rpc.method,
      item.kind == QqSearchKind.album
          ? {...rpc.params, 'order': 2}
          : rpc.params,
      requestKey: slot,
      comm: profile,
      cancellation: cancellation,
    );
    return parseQqCollectionPage(item.kind, data, offset, size);
  }

  Future<QqTrack> songDetail(QqRecommendedSong reference) async {
    if (reference.track != null && reference.track!.mediaMid != null) {
      return reference.track!;
    }
    return _songDetail(
      mid: reference.track?.mid ?? '',
      songType: reference.track?.songType ?? 0,
      songId: reference.songId ?? 0,
    );
  }

  Future<QqTrack> detail(String mid, {int songType = 0}) {
    if (!validQqMid(mid) || songType < 0) {
      throw ArgumentError('Invalid song identity');
    }
    return _songDetail(mid: mid, songType: songType, songId: 0);
  }

  Future<QqTrack> _songDetail({
    required String mid,
    required int songType,
    required int songId,
  }) async {
    final data = await _call(
      'song-detail:$mid:$songType:$songId',
      'music.pf_song_detail_svr',
      'get_song_detail_yqq',
      {'song_mid': mid, 'song_type': songType, 'song_id': songId},
      requestKey: 'req_1',
      comm: _Comm.web,
      ttl: const Duration(hours: 1),
    );
    return parseQqSongDetail(data, expectedMid: mid, expectedSongId: songId);
  }

  /// A provisional address, never a playable source until the CDN is checked.
  Future<({Uri uri, QqSessionSnapshot session})> playbackTicket(
    QqTrack track,
    OnlineQuality quality, {
    PcmCancellation? speculative,
  }) async {
    if (!validQqMid(track.mid) ||
        track.songType < 0 ||
        (track.mediaMid != null && !validQqMid(track.mediaMid!))) {
      throw ArgumentError('Invalid song identity');
    }
    final snapshot = speculative == null ? await _prepare() : sessions.snapshot;
    if (speculative != null) {
      _active(snapshot);
      speculative.check();
      final expires = snapshot.credential?.expiresAt;
      if (snapshot.credential == null ||
          (expires != null &&
              !expires.isAfter(_now().add(const Duration(minutes: 5))))) {
        throw const OnlineException(OnlineErrorKind.sessionExpired);
      }
    }
    final data = await _call(
      'url:${track.identity}:${quality.name}',
      'music.vkey.GetVkey',
      'UrlGetVkey',
      qqPlaybackParameters(
        track,
        quality,
        guid: qqStableGuid(sessions.deviceId),
        accountId: snapshot.credential!.accountId,
      ),
      requestKey: 'req_1',
      ttl: const Duration(seconds: 30),
      captured: snapshot,
      speculative: speculative,
    );
    final uri = qqPlaybackUri(data, track, quality);
    if (uri == null) {
      throw const OnlineException(OnlineErrorKind.unavailable);
    }
    _active(snapshot);
    return (uri: uri, session: snapshot);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_subscription.cancel());
    _coordinator.close();
    _transport.close();
  }
}

class _RpcOutcome {
  const _RpcOutcome.data(this.data) : challenge = null;
  const _RpcOutcome.challenge(this.challenge) : data = null;
  final Map<String, Object?>? data;
  final QqSecurityChallenge? challenge;
}

class _QqRpcException extends OnlineException implements OnlineResponseCodes {
  const _QqRpcException(
    super.kind, {
    this.httpStatus = 200,
    this.level,
    this.apiCode,
    super.retryAt,
  });

  @override
  final int httpStatus;
  final _RpcLevel? level;
  @override
  final int? apiCode;

  @override
  OnlineException withRetryAt(DateTime value) => _QqRpcException(
    kind,
    httpStatus: httpStatus,
    level: level,
    apiCode: apiCode,
    retryAt: value,
  );

  @override
  String toString() {
    final code = apiCode;
    final details = code == null
        ? 'HTTP $httpStatus'
        : 'HTTP $httpStatus，${level!.label}业务码 $code';
    return '${super.toString()}（$details）';
  }
}

String qqStableGuid(String deviceId) {
  var hash = BigInt.parse('1125899906842597');
  final mask = (BigInt.one << 64) - BigInt.one;
  for (final value in deviceId.codeUnits) {
    hash = ((hash ^ BigInt.from(value)) * BigInt.parse('1099511628211')) & mask;
  }
  final positive = hash & ((BigInt.one << 63) - BigInt.one);
  return ((positive % BigInt.from(9000000000)) + BigInt.from(1000000000))
      .toString();
}
