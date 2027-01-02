import 'dart:async';
import 'dart:convert';

import '../../audio/controlled_pcm.dart';
import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import '../network/qq_account_transport.dart';
import '../network/source_tls_failure.dart';
import '../network/request_coordinator.dart';
import 'auth/qq_auth_client.dart';
import 'auth/qq_auth_error.dart';
import 'auth/qq_credential.dart';
import 'auth/qq_login_protocol.dart';
import 'auth/qq_session_manager.dart';
import 'qq_catalog_collection.dart';
import 'qq_catalog_item.dart';
import 'qq_home_models.dart';
import 'qq_membership.dart';
import 'qq_home_parser.dart';
import 'qq_request_protocol.dart';
import 'qq_response_parser.dart';
import 'qq_rpc_error.dart';
import 'qq_singer_albums.dart';
import 'qq_track.dart';

part 'qq_liked_songs.dart';

enum _Comm { playback, personalized, playlist, web, signedApp }

enum _ResponseShape { standard, feed, radio, recentPlaylists }

// Only derive fields that have a consumer. A tile with a known nickname
// can request just the avatar, and vice versa.
final class _ProfileFields {
  _ProfileFields(this._result);
  final Future<QqProfile?> _result;
  late final avatar = _result.then((value) => value?.avatar);
  late final nickname = _result.then((value) => value?.nickname);
}

/// Authenticated QQ catalog/recommendation operations share one bounded queue.
/// A captured epoch owns every cache entry and every response publication.
class QqAccountApi {
  QqAccountApi({
    required this.sessions,
    QqAccountTransport? transport,
    RequestCoordinator? coordinator,
    this._renewClient,
    this.monitorMembership = false,
    DateTime Function()? now,
  }) : _transport = transport ?? IoQqAccountTransport(),
       _coordinator = coordinator ?? RequestCoordinator(),
       _now = now ?? DateTime.now {
    _epoch = sessions.epoch;
    _subscription = sessions.changes.listen((_) {
      _syncSession();
      _likes?._syncSession();
    });
  }
  final QqSessionManager sessions;
  QqLikedSongs? _likes;
  QqLikedSongs get likes => _likes ??= QqLikedSongs._(this);
  final QqAccountTransport _transport;
  final RequestCoordinator _coordinator;
  final QqAuthClient? _renewClient;
  final DateTime Function() _now;
  late final StreamSubscription<QqSessionStatus> _subscription;
  late int _epoch;
  bool _closed = false;
  String _verifiedCookie = '';
  int _verificationSequence = 0;
  _ProfileFields? _profile;
  int? _profileEpoch;
  PcmCancellation? _profileWork;
  Future<void>? _renewing;
  int? _renewingEpoch;
  DateTime? _renewFailedAt;
  int? _renewFailedEpoch;
  QqVerify? verify;

  void _syncSession() {
    if (sessions.epoch == _epoch) return;
    _epoch = sessions.epoch;
    _verifiedCookie = '';
    _setProfileEpoch(_epoch);
    _expiry?.cancel();
    _membershipWork?.cancel();
    _memberFlight = null;
    _member = null;
    _checkedMembership = null;
    _coordinator.invalidate(
      reason: sessions.status == QqSessionStatus.expired
          ? OnlineErrorKind.sessionExpired
          : OnlineErrorKind.sessionChanged,
    );
  }

  void _setProfileEpoch(int? epoch) {
    if (_profileEpoch == epoch) return;
    _profileEpoch = epoch;
    _profile = null;
    _profileWork?.cancel();
    _profileWork = null;
  }

  Future<Uri?> profileAvatar(QqAccount account) =>
      _profileFor(account)?.avatar ?? Future.value();

  Future<String?> profileNickname(QqAccount account) =>
      _profileFor(account)?.nickname ?? Future.value();

  // Both account surfaces share one lookup per credential epoch. The result
  // is display data only and must never replace a login or restart playback.
  _ProfileFields? _profileFor(QqAccount account) {
    final snapshot = sessions.snapshot;
    if (_closed || !identical(snapshot.credential?.account, account)) {
      return null;
    }
    _setProfileEpoch(snapshot.epoch);
    return _profile ??= _ProfileFields(_getProfile(snapshot));
  }

  Future<QqProfile?> _getProfile(QqSessionSnapshot snapshot) async {
    final credential = snapshot.credential!;
    final id = credential.accountId;
    final work = _profileWork = PcmCancellation();
    final limit = Timer(const Duration(seconds: 5), work.cancel);
    try {
      QqProfile? web;
      try {
        web = await _getWebProfile(snapshot, work);
      } on Exception {
        _active(snapshot);
        work.check();
      }
      if (credential.account.nickname != null || web?.nickname != null) {
        return web;
      }

      // Some phone logins only expose the nickname in the app profile. Share
      // the five-second budget, outside the playback queue. Speculation cannot
      // request verification, renew or expire the active session.
      try {
        final result = await work.until(
          _post(
            snapshot,
            'music.UserInfo.userInfoServer',
            'GetLoginUserInfo',
            const {},
            'userInfo',
            _Comm.signedApp,
            _ResponseShape.standard,
            speculative: work,
          ),
        );
        _active(snapshot);
        final app = qqProfile(result.data, id);
        return (nickname: app.nickname, avatar: web?.avatar ?? app.avatar);
      } on Exception {
        _active(snapshot);
        return web;
      }
    } on Exception {
      return null;
    } finally {
      limit.cancel();
      if (identical(_profileWork, work)) _profileWork = null;
    }
  }

  Future<QqProfile?> _getWebProfile(
    QqSessionSnapshot snapshot,
    PcmCancellation work,
  ) async {
    _active(snapshot);
    work.check();
    final credential = snapshot.credential!;
    final id = credential.accountId;
    // Keep this optional GET out of the playback queue and its cooldowns.
    final response = await work.until(
      _transport.send(
        QqAccountRequest(
          uri: Uri.https(
            'c6.y.qq.com',
            '/rsc/fcgi-bin/fcg_get_profile_homepage.fcg',
            {
              'g_tk': '${qqQrToken(credential.musicKey, seed: 5381)}',
              'format': 'json',
              'inCharset': 'utf-8',
              'outCharset': 'utf-8',
              'notice': '0',
              'cid': '205360838',
              'needNewCode': '0',
              'loginUin': id,
              'hostUin': '0',
              'userid': id,
              'reqfrom': '1',
            },
          ),
          cookie: credential.cookie,
          userAgent: qqWebUserAgent,
          origin: 'https://y.qq.com',
          cancellation: work,
        ),
      ),
    );
    work.check();
    _active(snapshot);
    if (response.status != 200) return null;
    // The web endpoint can wrap its JSON object in a callback.
    final text = response.text;
    final start = text.indexOf('{'), end = text.lastIndexOf('}');
    if (start < 0 || end < start) return null;
    final root = qqObject(jsonDecode(text.substring(start, end + 1)));
    final data = root['data'];
    if (qqInt(root['code'] ?? 0) != 0 || data is! Map<String, Object?>) {
      return null;
    }
    // The homepage can also contain other users and playlist logos.
    final profile =
        data['creator'] ?? data['user'] ?? data['profile'] ?? data['userInfo'];
    return qqProfile(profile ?? data, id, nested: profile != null);
  }

  final bool monitorMembership;
  final _membershipChanges = StreamController<void>.broadcast(sync: true);
  Stream<void> get membershipChanges => _membershipChanges.stream;
  QqMembership? _member;
  DateTime? _validUntil;
  Timer? _expiry;
  int? _memberEpoch;
  DateTime? _checkedMembership;
  PcmCancellation? _membershipWork;
  Future<void>? _memberFlight;
  bool? get membership {
    final m = _member;
    return _memberEpoch == sessions.epoch &&
            m != null &&
            (_validUntil?.isAfter(_now()) ?? false) &&
            (m.until == null || m.until!.isAfter(_now()))
        ? m.vip
        : null;
  }

  OnlineQuality officialQuality(OnlineQuality q) =>
      membership == false ? OnlineQuality.standard : q;

  Future<void> refreshMembership({bool force = false}) {
    final snapshot = sessions.snapshot;
    if (_closed || snapshot.credential == null) return Future.value();
    if (_memberEpoch == snapshot.epoch && _memberFlight != null) {
      return _memberFlight!;
    }
    final last = _checkedMembership;
    if (!force &&
        _memberEpoch == snapshot.epoch &&
        last != null &&
        _now().difference(last) <
            Duration(minutes: membership == null ? 1 : 10)) {
      return Future.value();
    }
    if (_memberEpoch != snapshot.epoch) {
      _member = null;
      _expiry?.cancel();
      _membershipWork?.cancel();
    }
    _memberEpoch = snapshot.epoch;
    _checkedMembership = _now();
    final work = _membershipWork = PcmCancellation();
    final limit = Timer(const Duration(seconds: 4), work.cancel);
    return _memberFlight = () async {
      try {
        final outcome = await _coordinator.runTransient(
          cancellation: work,
          request: () => _post(
            snapshot,
            'VipLogin.VipLoginInter',
            'vip_login_base',
            {},
            'membership',
            _Comm.signedApp,
            _ResponseShape.standard,
            speculative: work,
          ),
        );
        work.check();
        _active(snapshot);
        final value = outcome.data == null
            ? null
            : parseQqMembership(outcome.data!, _now());
        if (value != null) {
          final before = membership;
          _member = value;
          final maxAge = _now().add(const Duration(minutes: 10));
          _validUntil = value.until != null && value.until!.isBefore(maxAge)
              ? value.until
              : maxAge;
          _expiry?.cancel();
          _expiry = Timer(_validUntil!.difference(_now()), () {
            if (!_closed && sessions.isCurrent(snapshot)) {
              _member = null;
              _checkedMembership = null;
              _membershipChanges.add(null);
            }
          });
          if ((before == false) != (membership == false)) {
            _membershipChanges.add(null);
          }
        }
      } on SourceTlsFailure {
        // Not a completed lookup. Keep any valid status, but recheck on the
        // next explicit attempt, subject to the same account request pacing.
        if (identical(work, _membershipWork) && sessions.isCurrent(snapshot)) {
          _checkedMembership = null;
        }
        rethrow;
      } on Exception {
        // A profile lookup must not clear the session or invent a negative membership.
      } finally {
        limit.cancel();
        if (identical(work, _membershipWork)) {
          _membershipWork = null;
          _memberFlight = null;
        }
      }
    }();
  }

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
      if (error.secureFailure case final tls?) throw tls;
      if (sessions.isCurrent(previous)) {
        _renewFailedEpoch = previous.epoch;
        _renewFailedAt = _now();
        // A generic rejection also covers gateway errors (e.g. HTTP 502).
        // Only an explicit authentication failure can invalidate the login.
        if (error.kind == QqAuthErrorKind.expired ||
            error.kind == QqAuthErrorKind.disabled ||
            error.httpStatus == 401) {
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
    bool collectionPage = false,
    Duration ttl = const Duration(minutes: 5),
    bool refresh = false,
    bool retrySoftFailure = false,
    QqSessionSnapshot? captured,
    PcmCancellation? observer,
    void Function(bool waiting)? onVerification,
    void Function(Map<String, Object?>)? validateData,
    PcmCancellation? speculative,
    PcmCancellation? cancellation,
  }) async {
    final snapshot = captured ?? await _prepare();
    _active(snapshot);
    // Renewal can finish before the change event. Invalidate old requests
    // before queuing the first one with the new credentials.
    _syncSession();
    observer?.check();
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
    Future<_RpcOutcome> send({String? cookie}) async {
      final outcome = await _post(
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
      if (outcome.data case final data?) validateData?.call(data);
      return outcome;
    }

    // A silent radio preview shares account pacing, but a slow response must
    // not hold up a playback ticket. Interactive draws keep normal priority.
    final runTransient = collectionPage
        ? _coordinator.runCollectionPage
        : shape == _ResponseShape.radio && speculative != null
        ? _coordinator.runOptional
        : _coordinator.runTransient;
    final first = cancellation == null
        ? await _coordinator.run<_RpcOutcome>(
            cacheKey,
            ttl: ttl,
            refresh: refresh,
            retrySoftFailure: retrySoftFailure,
            speculative: speculative,
            request: send,
          )
        : await runTransient(cancellation: cancellation, request: send);
    observer?.check();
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
    final QqVerificationResult? result;
    onVerification?.call(true);
    try {
      final verification = verifier(first.challenge!);
      result =
          await ((cancellation ?? observer)?.until(verification) ??
              verification);
    } finally {
      onVerification?.call(false);
    }
    observer?.check();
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
        : await runTransient(
            cancellation: cancellation,
            request: () => send(cookie: cookie),
          );
    observer?.check();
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
      _Comm.personalized => qqPersonalizedComm(credential),
      _Comm.web => qqWebComm(credential),
      _Comm.playback || _Comm.playlist => qqPlaybackComm(credential),
    };
    final userAgent = switch (comm) {
      _Comm.personalized || _Comm.web => qqWebUserAgent,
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
      if (error.secureFailure case final tls?) throw tls;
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
      throw QqRpcException(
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
      throw QqRpcException(
        OnlineErrorKind.rejected,
        httpStatus: response.status,
      );
    }
    if (response.status != 200) {
      throw QqRpcException(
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
      QqRpcLevel.root,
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
          QqRpcLevel.module,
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
        QqRpcLevel.payload,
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
          QqRpcLevel.item,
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
    QqRpcLevel level, {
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
    throw QqRpcException(kind, level: level, apiCode: code);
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
    bool background = false,
  }) async {
    final owner = cancellation ?? PcmCancellation();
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
      captured: session ?? (background ? sessions.snapshot : null),
      cancellation: owner,
      speculative: background ? owner : null,
    );
    return parseQqRadioTracks(data);
  }

  /// Like the QQ pack's QqRadioRepository: at most four sequential draws for
  /// one batch. Keep seen identities local; the wire `song_ids` stays empty.
  Future<List<QqTrack>> radioBatch({
    required QqSessionSnapshot session,
    required PcmCancellation cancellation,
    Set<String> existingMids = const {},
    bool background = false,
  }) async {
    // A playing queue can outlive a credential renewal, but never its login.
    if (!sessions.isSameLogin(session)) {
      throw const OnlineException(OnlineErrorKind.sessionChanged);
    }
    session = sessions.snapshot;
    final tracks = <String, QqTrack>{};
    for (
      var round = 0;
      round < 4 && tracks.length < qqRadioBatchSize;
      round++
    ) {
      cancellation.check();
      _active(session);
      final page = await radio(
        session: session,
        cancellation: cancellation,
        background: background,
      );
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

  /// Authenticated virtual playlist: dirid 201, never public disstid 201.
  /// Publish only a complete read so Play All cannot silently queue a prefix.
  Future<List<QqTrack>> likedSongs({
    required QqSessionSnapshot session,
    required PcmCancellation cancellation,
    bool background = false,
  }) async {
    session = await _prepareLikes(session, cancellation);
    final tracks = <String, QqTrack>{};
    var offset = 0;
    while (true) {
      cancellation.check();
      _active(session);
      final page = await _playlistPage(
        dissId: 0,
        dirId: 201,
        offset: offset,
        size: 100,
        // CgiGetDiss needs the same web profile as regular playlists; mobile
        // comm can return incorrect song types (MusicOne's QqPlaylistPaging).
        comm: _Comm.playlist,
        session: session,
        cancellation: cancellation,
        // An unattended refresh must not open a verification dialog or
        // invalidate the login on a speculative response.
        speculative: background ? cancellation : null,
      );
      cancellation.check();
      _active(session);
      final before = tracks.length;
      for (final track in page.tracks) {
        tracks.putIfAbsent(track.mid, () => track);
      }
      // Reject a stalled/overlapping response instead of looping forever or
      // presenting a partial list as a successful empty/complete collection.
      if (page.hasMore &&
              (page.nextOffset <= offset || tracks.length == before) ||
          page.nextOffset == offset && (page.total ?? 0) > offset) {
        throw const OnlineException(OnlineErrorKind.malformedResponse);
      }
      if (!page.hasMore) return List.unmodifiable(tracks.values);
      offset = page.nextOffset;
    }
  }

  Future<QqSessionSnapshot> _prepareLikes(
    QqSessionSnapshot session,
    PcmCancellation cancellation,
  ) async {
    cancellation.check();
    _active(session);
    final prepared = await _prepare();
    cancellation.check();
    if (!sessions.isSameLogin(session)) {
      throw const OnlineException(OnlineErrorKind.sessionChanged);
    }
    return prepared;
  }

  Future<QqTrack> _writeLike(
    QqTrack track, {
    required bool liked,
    required QqSessionSnapshot session,
    required PcmCancellation cancellation,
  }) async {
    session = await _prepareLikes(session, cancellation);
    if (track.songId == null) {
      final detail = await _songDetail(
        mid: track.mid,
        songType: track.songType,
        songId: 0,
        session: session,
        cancellation: cancellation,
      );
      if (!track.matchesDetail(detail)) {
        throw const OnlineException(OnlineErrorKind.malformedResponse);
      }
      track = track.withDetail(detail);
    }
    final id = track.songId;
    if (id == null || id <= 0 || track.songType < 0) {
      throw const OnlineException(OnlineErrorKind.malformedResponse);
    }
    // MusicOne QqFavoriteProtocol: mobile comm for writes, web for reads.
    // Transient writes bypass the response cache, including add/delete/add.
    await _call(
      'like:$id',
      'music.musicasset.PlaylistDetailWrite',
      liked ? 'AddSonglist' : 'DelSonglist',
      {
        'dirId': 201,
        'tid': 0,
        'bFmtUtf8': true,
        'source': 'normal',
        'v_songInfo': [
          {'songId': id, 'songType': track.songType},
        ],
      },
      captured: session,
      cancellation: cancellation,
      validateData: (data) {
        // Only the envelope's login codes invalidate credentials. retCode
        // describes the directory change itself (QqFavoriteProtocol.kt).
        final code = qqInt(data['retCode']);
        if (code == null) {
          throw const OnlineException(OnlineErrorKind.malformedResponse);
        }
        if (code != 0) {
          throw QqRpcException(
            OnlineErrorKind.operationRejected,
            level: QqRpcLevel.payload,
            apiCode: code,
          );
        }
      },
    );
    return track;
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
    QqSessionSnapshot? session,
    PcmCancellation? cancellation,
  }) async {
    final id = int.tryParse(playlist.id) ?? 0;
    if (id <= 0 || offset < 0 || offset > 10000 || size < 1 || size > 100) {
      throw ArgumentError('Invalid playlist page');
    }
    // The page owns the login, but its credentials may need renewal after idle.
    cancellation?.check();
    if (session != null) _active(session);
    final prepared = await _prepare();
    if (session != null && !sessions.isSameLogin(session)) {
      throw const OnlineException(OnlineErrorKind.sessionChanged);
    }
    return _playlistPage(
      dissId: id,
      dirId: 0,
      offset: offset,
      size: size,
      comm: _Comm.playlist,
      session: prepared,
      cancellation: cancellation,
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
    PcmCancellation? speculative,
  }) async {
    final data = await _call(
      'playlist:$dissId:$dirId:$offset:$size',
      'music.srfDissInfo.DissInfo',
      'CgiGetDiss',
      qqDissParameters(dissId, dirId, offset, size),
      requestKey: 'playlist',
      comm: comm,
      collectionPage: dissId == 0 && dirId == 201,
      captured: session,
      cancellation: cancellation,
      speculative: speculative,
    );
    return parseQqPlaylistPage(data, offset: offset, size: size);
  }

  Future<QqSingerAlbumPage> singerAlbums(
    QqCatalogItem singer, {
    required int offset,
    required PcmCancellation cancellation,
    QqSessionSnapshot? session,
  }) async {
    final rpc = qqSingerAlbumsRpc(singer, offset);
    final data = await _call(
      'singer-albums:${singer.id}:$offset',
      rpc.module,
      rpc.method,
      rpc.params,
      requestKey: 'artist',
      comm: _Comm.personalized,
      cancellation: cancellation,
      captured: session,
    );
    return parseQqSingerAlbumPage(data, offset);
  }

  Future<QqPlaylistPage> collectionTracks(
    QqCatalogItem item, {
    required int offset,
    required int size,
    required PcmCancellation cancellation,
  }) async {
    final rpc = qqCollectionRpc(item, offset: offset, size: size);
    final (slot, profile) = switch (item.kind) {
      QqSearchKind.playlist => ('playlist', _Comm.playlist),
      QqSearchKind.singer => ('req_0', _Comm.signedApp),
      QqSearchKind.album ||
      QqSearchKind.song => throw ArgumentError('Not an account collection'),
    };
    final data = await _call(
      'collection:${item.kind.name}:${item.id}:$offset',
      rpc.module,
      rpc.method,
      rpc.params,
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
    QqSessionSnapshot? session,
    PcmCancellation? cancellation,
  }) async {
    final data = await _call(
      'song-detail:$mid:$songType:$songId',
      'music.pf_song_detail_svr',
      'get_song_detail_yqq',
      {'song_mid': mid, 'song_type': songType, 'song_id': songId},
      requestKey: 'req_1',
      comm: _Comm.web,
      ttl: const Duration(hours: 1),
      captured: session,
      cancellation: cancellation,
    );
    return parseQqSongDetail(data, expectedMid: mid, expectedSongId: songId);
  }

  /// A provisional address, never a playable source until the CDN is checked.
  Future<({Uri uri, List<Uri> candidates, QqSessionSnapshot session})>
  playbackTicket(
    QqTrack track,
    OnlineQuality quality, {
    PcmCancellation? speculative,
    PcmCancellation? observer,
    void Function(bool waiting)? onVerification,
    bool web = false,
    bool manualRetry = false,
    bool Function(Uri)? isRejected,
  }) async {
    if (!validQqMid(track.mid) ||
        track.songType < 0 ||
        (track.mediaMid != null && !validQqMid(track.mediaMid!))) {
      throw ArgumentError('Invalid song identity');
    }
    final snapshot = speculative == null ? await _prepare() : sessions.snapshot;
    observer?.check();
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
        web: web,
      ),
      requestKey: 'req_1',
      comm: web ? _Comm.web : _Comm.playback,
      observer: observer,
      onVerification: onVerification,
      validateData: (data) => qqPlaybackCandidates(data, track, quality),
      ttl: const Duration(seconds: 30),
      refresh: manualRetry,
      retrySoftFailure: manualRetry,
      captured: snapshot,
      speculative: speculative,
    );
    // The shared ticket and its validation must be independent of which
    // addresses this particular caller has already inspected.
    final candidates = qqPlaybackCandidates(
      data,
      track,
      quality,
      isRejected: isRejected,
    );
    _active(snapshot);
    return (uri: candidates.first, candidates: candidates, session: snapshot);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _likes?._close();
    _setProfileEpoch(null);
    unawaited(_subscription.cancel());
    _membershipWork?.cancel();
    _expiry?.cancel();
    unawaited(_membershipChanges.close());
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
