import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../audio/controlled_audio_lease.dart';
import '../../audio/controlled_encoded.dart';
import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../../diagnostics/diagnostic_failure.dart';
import '../../lyrics/lyric_disk_cache.dart';
import '../../lyrics/timed_lyrics.dart';
import '../domain/online_error.dart';
import '../domain/playback_source.dart';
import '../lx/fixture/lx_fixture_wave.dart';
import '../lx/lx_audio_check.dart';
import '../lx/lx_audio_media.dart';
import '../lx/lx_media_inspection.dart';
import '../lx/lx_network.dart';
import '../lx/lx_preload_budget.dart';
import '../lx/lx_request_error.dart';
import '../network/qq_http_transport.dart';
import '../network/request_coordinator.dart';
import 'auth/qq_login_protocol.dart';
import 'auth/qq_session_manager.dart';
import 'qq_account_api.dart';
import 'qq_catalog_collection.dart';
import 'qq_catalog_item.dart';
import 'qq_home_models.dart';
import 'qq_lyric_source.dart';
import 'qq_public_search.dart';
import 'qq_request_protocol.dart';
import 'qq_response_parser.dart';
import 'qq_track.dart';

/// QQ catalog and playback, with signed operations delegated to the account
/// API. The public transport never receives account cookies.
class QqMusicClient
    implements PreloadPlaybackSource, CancellablePlaybackSource {
  QqMusicClient({
    QqHttpTransport? transport,
    RequestCoordinator? coordinator,
    DateTime Function()? now,
    String? guid,
    this.accountApi,
    this.mediaOpen,
    this.lyricDiskCache,
  }) : _transport = transport ?? IoQqHttpTransport(),
       _coordinator = coordinator ?? RequestCoordinator(now: now),
       _now = now ?? DateTime.now,
       _guid = guid ?? _newGuid() {
    if (!RegExp(r'^\d{10}$').hasMatch(_guid)) {
      throw ArgumentError('Invalid GUID');
    }
  }

  final QqHttpTransport _transport;
  final RequestCoordinator _coordinator;
  final DateTime Function() _now;
  final String _guid;
  final QqAccountApi? accountApi;
  final LxMediaOpen? mediaOpen;
  final _lifetime = PcmCancellation();
  int _nextStreamId = 0;
  // Only definitive failures for this exact ticket, track, session and tier.
  final _rejected =
      <
        (int?, String, OnlineQuality, int, Uri),
        (DateTime, LxAudioCheckFailure)
      >{};
  bool _closed = false;
  @override
  String get sourceId => 'qq';
  static final _musicUri = Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg');

  Future<QqSearchPage> search(
    String query, {
    int page = 1,
    int pageSize = 30,
    QqSearchKind kind = QqSearchKind.song,
  }) {
    final text = qqSearchQuery(query, page: page, pageSize: pageSize);
    return _search(
      text,
      page,
      kind == QqSearchKind.singer ? min(20, pageSize) : pageSize,
      kind,
    );
  }

  Future<QqSearchPage> _search(
    String text,
    int page,
    int pageSize,
    QqSearchKind kind,
  ) async {
    final account = accountApi;
    final sessions = account?.sessions;
    // Startup restores the vault asynchronously. A fast search must not be
    // sent as anonymous while the saved account is still being read.
    if (sessions?.status == QqSessionStatus.loading) {
      await sessions!.initialize();
    }
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    final snapshot = sessions?.snapshot;
    if (snapshot?.credential != null) {
      return account!.search(text, page: page, pageSize: pageSize, kind: kind);
    }
    // A failed signed search is not replayed automatically. A new user
    // search with no credential can still use the public catalog.
    void checkSession() {
      if (snapshot != null && !sessions!.isCurrent(snapshot)) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
    }

    try {
      final result = await _coordinator.run(
        jsonEncode([
          'search',
          snapshot?.epoch,
          kind.name,
          text,
          page,
          pageSize,
        ]),
        ttl: const Duration(minutes: 10),
        request: () async {
          checkSession();
          final root = await _json(
            qqPublicSearchRequest(
              text,
              page,
              pageSize,
              searchId: newQqSearchId(),
              kind: kind,
            ),
          );
          checkSession();
          final song = qqObject(root[qqPublicSearchModule] ?? root['req']);
          _checkCode(song);
          final data = qqObject(song['data']);
          for (final field in const ['code', 'subcode']) {
            if (qqInt(data[field]) != null) _checkCode(data, field: field);
          }
          if (data['meta'] is Map &&
              (qqInt((data['meta'] as Map)['is_filter']) ?? 0) < 0) {
            throw const OnlineException(OnlineErrorKind.rejected);
          }
          return parseQqSearchPage(data, page, pageSize, kind: kind);
        },
      );
      checkSession();
      return result;
    } on OnlineException catch (error) {
      checkSession();
      if (error.kind == OnlineErrorKind.rejected) {
        // The rejection describes the anonymous route, including its current
        // cooldown. It does not prove that QQ requires login for every search.
        throw QqAnonymousSearchRejected(retryAt: error.retryAt);
      }
      rethrow;
    }
  }

  Future<QqPlaylistPage> collectionTracks(
    QqCatalogItem item, {
    required int offset,
    int size = 30,
    required PcmCancellation cancellation,
  }) async {
    final rpc = qqCollectionRpc(item, offset: offset, size: size);
    final account = accountApi, sessions = account?.sessions;
    if (sessions?.status == QqSessionStatus.loading) {
      await sessions!.initialize();
    }
    final owner = sessions?.snapshot;
    cancellation.check();
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    if (owner?.credential != null) {
      return account!.collectionTracks(
        item,
        offset: offset,
        size: size,
        cancellation: cancellation,
      );
    }
    void check() {
      cancellation.check();
      if (owner != null && !sessions!.isCurrent(owner)) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
    }

    final result = await _coordinator.runTransient(
      cancellation: cancellation,
      request: () async {
        check();
        final data = await _module(
          rpc.module,
          rpc.method,
          rpc.params,
          cancellation: cancellation,
        );
        check();
        for (final field in ['code', 'subcode']) {
          if (data.containsKey(field)) _checkCode(data, field: field);
        }
        return parseQqCollectionPage(item.kind, data, offset, size);
      },
    );
    check();
    return result;
  }

  final LyricDiskCache? lyricDiskCache;
  late final _lyrics = QqLyricSource(_readLyrics, _now, disk: lyricDiskCache);

  Future<TimedLyrics> lyrics(QqTrack track, PcmCancellation cancellation) {
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    return _lyrics.load(track, cancellation);
  }

  Future<Map<String, Object?>> _readLyrics(
    QqHttpRequest request,
    String? module,
  ) => _coordinator.runTransient(
    cancellation: request.cancellation!,
    request: () async {
      final root = await _json(request);
      final Map<String, Object?> data;
      if (module == null) {
        data = root;
      } else {
        final result = qqObject(root[module]);
        _checkCode(result);
        data = qqObject(result['data']);
      }
      for (final field in const ['code', 'retcode', 'subcode']) {
        if (data.containsKey(field)) _checkCode(data, field: field);
      }
      return data;
    },
  );

  Future<QqTrack> detail(String mid, {int songType = 0}) {
    if (accountApi?.sessions.snapshot.credential != null) {
      return accountApi!.detail(mid, songType: songType);
    }
    return publicDetail(mid, songType: songType);
  }

  /// Catalog metadata only. Downloads must not use account cookies or tickets.
  Future<QqTrack> publicDetail(String mid, {int songType = 0}) {
    if (!validQqMid(mid) || songType < 0) {
      throw ArgumentError('Invalid song identity');
    }
    return _coordinator.run(
      jsonEncode(['detail', mid, songType]),
      ttl: const Duration(hours: 24),
      request: () async {
        final data = await _module(
          'music.pf_song_detail_svr',
          'get_song_detail_yqq',
          {'song_mid': mid, 'song_type': songType, 'song_id': 0},
        );
        return parseQqSongDetail(data, expectedMid: mid);
      },
    );
  }

  @override
  Future<OnlineStream> resolve(QqTrack track, OnlineQuality quality) =>
      resolveCancellable(track, quality, PcmCancellation());

  @override
  Future<OnlineStream> resolveCancellable(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    DiagnosticTrace? trace,
  }) => _checked(track, quality, cancellation, trace: trace);

  void _validatePlaybackTrack(QqTrack track) {
    if (!validQqMid(track.mid) ||
        track.songType < 0 ||
        (track.mediaMid != null && !validQqMid(track.mediaMid!))) {
      throw ArgumentError('Invalid song identity');
    }
  }

  Future<Uri> _publicPlayback(
    QqTrack track,
    OnlineQuality quality, {
    PcmCancellation? speculative,
  }) => _coordinator.run(
    jsonEncode([
      'url',
      track.mid,
      track.mediaMid,
      track.songType,
      quality.name,
    ]),
    ttl: const Duration(seconds: 30),
    speculative: speculative,
    request: () async {
      final data = await _module(
        'music.vkey.GetVkey',
        'UrlGetVkey',
        qqPlaybackParameters(track, quality, guid: _guid, accountId: '0'),
        mobile: true,
        cancellation: speculative,
      );
      final selected = qqPlaybackUri(data, track, quality);
      if (selected == null) {
        throw const OnlineException(OnlineErrorKind.unavailable);
      }
      return selected;
    },
  );

  @override
  Future<ControlledOnlineStream> preload(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    required LxPreloadBudget budget,
    DiagnosticTrace? trace,
  }) async =>
      await _checked(track, quality, cancellation, budget: budget, trace: trace)
          as ControlledOnlineStream;

  Future<OnlineStream> _checked(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    LxPreloadBudget? budget,
    DiagnosticTrace? trace,
  }) async {
    _validatePlaybackTrack(track);
    cancellation.check();
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    final speculative = budget != null;
    if (speculative &&
        ((track.durationMs ?? 0) <= 0 || !budget.reserveScriptRequest())) {
      throw const OnlineException(OnlineErrorKind.operationRejected);
    }
    final account = accountApi;
    final sessions = account?.sessions;
    final owner = PcmCancellation();
    final work = PcmCancellation();
    final fromTask = cancellation.listen(work.cancel);
    final fromOwner = owner.listen(work.cancel);
    final removeLifetime = _lifetime.listen(owner.cancel);
    StreamSubscription<QqSessionStatus>? subscription;
    QqSessionSnapshot? session;
    void watch(QqSessionSnapshot? value) {
      if (sessions == null || value == null) return;
      session = value;
      if (!sessions.isCurrent(value)) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
      subscription ??= sessions.changes.listen((_) {
        if (!sessions.isCurrent(value)) owner.cancel();
      });
    }

    void release() {
      removeLifetime();
      unawaited(subscription?.cancel());
    }

    void check() {
      cancellation.check();
      if (_closed) throw const OnlineException(OnlineErrorKind.closed);
      if (session != null && !sessions!.isCurrent(session!)) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
      work.check();
    }

    var accepted = false;
    ControlledAudioInput? input;
    Timer? timeout;
    try {
      if (!speculative && sessions?.status == QqSessionStatus.loading) {
        await work.until(sessions!.initialize());
      }
      check();
      if (sessions?.status == QqSessionStatus.expired) {
        throw const OnlineException(OnlineErrorKind.sessionExpired);
      }
      if (sessions != null &&
          sessions.status != QqSessionStatus.anonymous &&
          sessions.status != QqSessionStatus.signedIn) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
      final initial = sessions?.snapshot;
      final Uri ticket;
      if (initial?.credential == null) {
        watch(initial);
        ticket = await work.until(
          _publicPlayback(
            track,
            quality,
            speculative: speculative ? work : null,
          ),
        );
      } else {
        if (speculative) watch(initial);
        final result = await work.until(
          account!.playbackTicket(
            track,
            quality,
            speculative: speculative ? work : null,
          ),
        );
        if (result.session.credential?.accountId !=
            initial!.credential!.accountId) {
          throw const OnlineException(OnlineErrorKind.sessionChanged);
        }
        // An explicit foreground renewal may advance the epoch.
        if (!speculative) watch(result.session);
        ticket = result.uri;
      }
      check();
      timeout = Timer(const Duration(seconds: 15), work.cancel);
      var ms = track.durationMs ?? 0;
      if (ms <= 0) {
        final detail = await work.until(
          publicDetail(track.mid, songType: track.songType),
        );
        if (detail.mid != track.mid ||
            detail.songType != track.songType ||
            (track.songId != null &&
                detail.songId != null &&
                detail.songId != track.songId)) {
          throw const LxAudioCheckFailure.missingTrackDuration();
        }
        ms = detail.durationMs ?? 0;
        if (ms <= 0) throw const LxAudioCheckFailure.missingTrackDuration();
      }
      check();
      final expectedCodec = switch (quality) {
        OnlineQuality.standard || OnlineQuality.high => 'mp3',
        _ => 'flac',
      };
      final inspection = trace?.active == true ? LxMediaInspection() : null;
      void recordMediaFailure(Object error, {bool cached = false}) {
        if (trace == null ||
            !trace.active ||
            inspection == null ||
            work.cancelled) {
          return;
        }
        trace.record(DiagnosticEvent.qqMediaFailure, {
          DiagnosticField.stage: inspection.stage,
          DiagnosticField.quality: quality,
          DiagnosticField.expectedMedium: expectedCodec == 'mp3'
              ? DiagnosticMedium.mp3
              : DiagnosticMedium.flac,
          DiagnosticField.durationMs: ms,
          DiagnosticField.measuredMs: inspection.measuredMs,
          DiagnosticField.medium: inspection.measuredMedium,
          DiagnosticField.signedTicket: initial?.credential != null,
          DiagnosticField.cached: cached,
          DiagnosticField.contentType: inspection.contentType,
          DiagnosticField.contentLength: inspection.contentLength,
          DiagnosticField.rangeStart: inspection.rangeStart,
          DiagnosticField.rangeEnd: inspection.rangeEnd,
          DiagnosticField.rangeTotal: inspection.rangeTotal,
          DiagnosticField.signature: inspection.signature,
          DiagnosticField.probeBytes: inspection.probeBytes,
          DiagnosticField.readError: inspection.readIssue,
          ...diagnosticFailure(error),
        });
      }

      final key = (session?.epoch, track.identity, quality, ms, ticket);
      _rejected.removeWhere((_, v) => !v.$1.isAfter(_now()));
      if (_rejected[key] case final previous?) {
        inspection?.stage = LxMediaProbeStage.cachedRejection;
        recordMediaFailure(previous.$2, cached: true);
        throw previous.$2;
      }
      final media = LxMediaTransport(
        ticket,
        owner,
        open: mediaOpen,
        trace: trace,
        source: DiagnosticSource.qq,
      );
      try {
        input = await work.until<ControlledAudioInput>(
          openLxAudio(
            media,
            work,
            check: LxAudioCheck(
              ms,
              expectedCodec: expectedCodec,
              inspection: inspection,
            ),
            preload: budget,
          ),
          discard: (late) => late.close(),
        );
      } on LxAudioCheckFailure catch (e) {
        check();
        recordMediaFailure(e);
        if (const {
          LxAudioCheckIssue.wrongDuration,
          LxAudioCheckIssue.wrongCodec,
          LxAudioCheckIssue.incompleteFlac,
        }.contains(e.issue)) {
          if (_rejected.length >= 64) _rejected.remove(_rejected.keys.first);
          _rejected[key] = (_now().add(const Duration(seconds: 30)), e);
          rethrow;
        }
        if (speculative) {
          throw const OnlineException(OnlineErrorKind.operationRejected);
        }
        rethrow;
      } on FixtureMediaException catch (e) {
        recordMediaFailure(e);
        if (e.kind == FixtureMediaFailure.denied) {
          throw const OnlineException(OnlineErrorKind.rejected);
        }
        throw OnlineException(
          speculative
              ? OnlineErrorKind.operationRejected
              : OnlineErrorKind.unsupportedFormat,
        );
      } on OnlineException catch (e) {
        recordMediaFailure(e);
        if (speculative &&
            canTryNextSource(e) &&
            e.kind != OnlineErrorKind.unavailable) {
          throw const OnlineException(OnlineErrorKind.operationRejected);
        }
        rethrow;
      }
      check();
      if (!speculative && input is ControlledEncodedInput && !input.seekable) {
        // Preserve the native QQ seek path only AFTER a successful media check,
        // using the inspected final CDN, not the original redirector.
        return OnlineStream(
          uri: media.resolvedMediaUri!,
          sourceId: sourceId,
          requestedQuality: quality,
        );
      }
      final owned = bindControlledAudioLease(input, release);
      if (owned == null) {
        const error = OnlineException(OnlineErrorKind.unsupportedFormat);
        inspection?.stage = LxMediaProbeStage.streamBinding;
        recordMediaFailure(error);
        throw error;
      }
      accepted = true;
      return ControlledOnlineStream(
        uri: Uri(scheme: 'motif-controlled', path: 'qq/${++_nextStreamId}'),
        sourceId: sourceId,
        requestedQuality: quality,
        input: owned,
        requireSeekable: speculative,
        owner: owner,
      );
    } on PcmCancelled {
      cancellation.check();
      if (_closed) throw const OnlineException(OnlineErrorKind.closed);
      if (session != null && !sessions!.isCurrent(session!)) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
      if (timeout != null && !timeout.isActive) {
        throw const LxRequestException(LxRequestFailure.timeout);
      }
      rethrow;
    } finally {
      timeout?.cancel();
      fromTask();
      fromOwner();
      if (!accepted) {
        release();
        work.cancel();
        owner.cancel();
        input?.close();
      }
    }
  }

  Future<Map<String, Object?>> _module(
    String module,
    String method,
    Map<String, Object?> params, {
    bool mobile = false,
    PcmCancellation? cancellation,
  }) async {
    final root = await _json(
      QqHttpRequest(
        uri: _musicUri,
        cancellation: cancellation,
        userAgent: mobile ? qqMusicUserAgent : qqWebUserAgent,
        origin: mobile ? null : 'https://y.qq.com',
        jsonBody: {
          'comm': mobile ? qqPlaybackComm(null) : qqWebComm(),
          'req_1': {'module': module, 'method': method, 'param': params},
        },
      ),
    );
    final item = qqObject(root['req_1']);
    _checkCode(item);
    final data = qqObject(item['data']);
    if (mobile && data['midurlinfo'] is List) {
      for (final row in (data['midurlinfo'] as List).take(10)) {
        if (row is Map && qqBlockingVkeyCodes.contains(qqInt(row['result']))) {
          _checkCode({'code': row['result']});
        }
      }
    }
    return data;
  }

  Future<Map<String, Object?>> _json(QqHttpRequest request) async {
    final response = await _transport.send(request);
    if (response.statusCode == 429 || response.statusCode == 503) {
      throw OnlineException(
        OnlineErrorKind.rateLimited,
        retryAt: _retryAt(response.retryAfter),
      );
    }
    if ({401, 403}.contains(response.statusCode) ||
        response.statusCode >= 300 && response.statusCode < 400) {
      throw const OnlineException(OnlineErrorKind.rejected);
    }
    if (response.statusCode != 200) {
      throw const OnlineException(OnlineErrorKind.transport);
    }
    if (response.body.trimLeft().startsWith('<')) {
      throw const OnlineException(OnlineErrorKind.rejected);
    }
    Map<String, Object?> root;
    try {
      root = qqObject(jsonDecode(response.body));
    } on FormatException {
      throw const OnlineException(OnlineErrorKind.malformedResponse);
    }
    _checkCode(root);
    return root;
  }

  void _checkCode(Map<String, Object?> value, {String field = 'code'}) {
    final code = qqInt(value[field]);
    if (code == null) {
      throw const OnlineException(OnlineErrorKind.malformedResponse);
    }
    if (qqBusinessRateLimitCodes.contains(code)) {
      throw const OnlineException(OnlineErrorKind.rateLimited);
    }
    if (qqCredentialExpiredCodes.contains(code)) {
      throw const OnlineException(OnlineErrorKind.authenticationRequired);
    }
    if (code != 0) throw const OnlineException(OnlineErrorKind.rejected);
  }

  DateTime? _retryAt(String? header) {
    if (header == null) return null;
    final seconds = int.tryParse(header.trim());
    if (seconds != null && seconds >= 0 && seconds <= 31536000) {
      return _now().add(Duration(seconds: seconds));
    }
    try {
      return HttpDate.parse(header);
    } on FormatException {
      return null;
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _lifetime.cancel();
    _rejected.clear();
    _lyrics.clear();
    _coordinator.close();
    _transport.close();
  }

  static String _newGuid() {
    final random = Random.secure();
    return '${random.nextInt(9) + 1}${List.generate(9, (_) => random.nextInt(10)).join()}';
  }
}

/// An anonymous QQ search was refused, or is waiting out a refusal cooldown.
final class QqAnonymousSearchRejected extends OnlineException {
  const QqAnonymousSearchRejected({super.retryAt})
    : super(OnlineErrorKind.rejected);

  @override
  QqAnonymousSearchRejected withRetryAt(DateTime value) =>
      QqAnonymousSearchRejected(retryAt: value);

  @override
  String toString() => 'QQ 音乐暂未接受未登录搜索。可以稍后重试，或登录 QQ 音乐后再试。';
}
