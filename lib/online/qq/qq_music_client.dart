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
import '../domain/playback_deadlines.dart';
import '../domain/playback_source.dart';
import '../lx/fixture/lx_fixture_wave.dart';
import '../lx/lx_audio_check.dart';
import '../lx/lx_audio_media.dart';
import '../lx/lx_media_inspection.dart';
import '../lx/lx_network.dart';
import '../lx/lx_preload_budget.dart';
import '../lx/lx_request_error.dart';
import '../lx/lx_selection_failure.dart';
import '../network/qq_http_transport.dart';
import '../network/request_coordinator.dart';
import 'auth/qq_login_protocol.dart';
import 'auth/qq_session_manager.dart';
import 'qq_account_api.dart';
import 'qq_catalog_collection.dart';
import 'qq_catalog_item.dart';
import 'qq_catalog_metadata.dart';
import 'qq_home_models.dart';
import 'qq_lyric_source.dart';
import 'qq_public_search.dart';
import 'qq_request_protocol.dart';
import 'qq_response_parser.dart';
import 'qq_rpc_error.dart';
import 'qq_singer_albums.dart';
import 'qq_track.dart';
import 'qq_track_comments.dart';

part 'qq_media_candidate.dart';

/// QQ catalog and playback, with signed operations delegated to the account
/// API. The public transport never receives account cookies.
class QqMusicClient implements PreloadPlaybackSource, RetryablePlaybackSource {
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
  bool _closed = false;
  @override
  String get sourceId => 'qq';
  static final _musicUri = Uri.https('u.y.qq.com', '/cgi-bin/musicu.fcg');

  Future<QqSearchPage> search(
    String query, {
    int page = 1,
    int pageSize = 30,
    QqSearchKind kind = QqSearchKind.song,
    PcmCancellation? cancellation,
  }) {
    final text = qqSearchQuery(query, page: page, pageSize: pageSize);
    final size = kind == QqSearchKind.singer ? min(20, pageSize) : pageSize;
    Future<QqSearchPage> fetch() async {
      final data = await _publicCatalogData(
        qqPublicSearchRequest(
          text,
          page,
          size,
          searchId: newQqSearchId(),
          kind: kind,
          cancellation: cancellation,
        ),
        qqPublicSearchModule,
        alternateSlot: 'req',
      );
      final meta = data['meta'];
      if (meta is Map && (qqInt(meta['is_filter']) ?? 0) < 0) {
        throw const OnlineException(OnlineErrorKind.rejected);
      }
      return parseQqSearchPage(data, page, size, kind: kind);
    }

    if (cancellation != null) {
      return _coordinator.runTransient(
        cancellation: cancellation,
        request: fetch,
      );
    }
    // Public metadata has no account owner. Logging in must neither put a
    // cookie on the wire nor reset this cache, pending read, or cooldown.
    return _coordinator.run(
      jsonEncode(['public-search', kind.name, text, page, size]),
      ttl: const Duration(minutes: 10),
      request: fetch,
    );
  }

  Future<Map<String, Object?>> _publicCatalogData(
    QqHttpRequest request,
    String slot, {
    String? alternateSlot,
  }) async {
    final root = await _json(request, publicCatalog: true);
    final block = qqObject(
      root[slot] ?? (alternateSlot == null ? null : root[alternateSlot]),
    );
    _checkCode(block, catalogLevel: QqRpcLevel.module);
    final data = qqObject(block['data']);
    for (final field in ['code', 'subcode']) {
      if (data.containsKey(field)) {
        _checkCode(data, field: field, catalogLevel: QqRpcLevel.payload);
      }
    }
    return data;
  }

  Future<QqPlaylistPage> collectionTracks(
    QqCatalogItem item, {
    required int offset,
    int size = 30,
    required PcmCancellation cancellation,
  }) async {
    if (item.kind == QqSearchKind.album) {
      final request = qqPublicAlbumTracksRequest(
        item,
        offset: offset,
        size: size,
        cancellation: cancellation,
      );
      return _coordinator.runTransient(
        cancellation: cancellation,
        request: () async {
          final data = await _publicCatalogData(request, 'req_0');
          cancellation.check();
          return parseQqCollectionPage(item.kind, data, offset, size);
        },
      );
    }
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

  Future<QqSingerAlbumPage> singerAlbums(
    QqCatalogItem singer, {
    required int offset,
    required PcmCancellation cancellation,
  }) async {
    final rpc = qqSingerAlbumsRpc(singer, offset);
    final account = accountApi, sessions = account?.sessions;
    if (sessions?.status == QqSessionStatus.loading) {
      await sessions!.initialize();
    }
    final owner = sessions?.snapshot;
    void check() {
      cancellation.check();
      if (_closed) throw const OnlineException(OnlineErrorKind.closed);
      if (owner != null && !sessions!.isCurrent(owner)) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
    }

    check();
    if (owner?.credential != null) {
      return account!.singerAlbums(
        singer,
        offset: offset,
        cancellation: cancellation,
        session: owner,
      );
    }
    final page = await _coordinator.runTransient(
      cancellation: cancellation,
      request: () async {
        check();
        final data = await _publicCatalogData(
          QqHttpRequest(
            uri: _musicUri,
            userAgent: qqWebUserAgent,
            origin: 'https://y.qq.com',
            cancellation: cancellation,
            jsonBody: {
              'comm': {...qqWebComm(), 'ct': 19, 'cv': 0},
              'artist': {
                'module': rpc.module,
                'method': rpc.method,
                'param': rpc.params,
              },
            },
          ),
          'artist',
        );
        check();
        return parseQqSingerAlbumPage(data, offset);
      },
    );
    check();
    return page;
  }

  /// Optional public prose has its own owner and never blocks song pages.
  Future<QqCatalogMetadata> collectionMetadata(
    QqCatalogItem item, {
    required PcmCancellation cancellation,
  }) async {
    final rpc = qqCatalogMetadataRpc(item);
    cancellation.check();
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    if (item.kind == QqSearchKind.singer) {
      final biography = await _coordinator.runOptional(
        cancellation: cancellation,
        request: () async {
          final response = await _transport.send(
            QqHttpRequest(
              uri: Uri.https(
                'c.y.qq.com',
                '/splcloud/fcgi-bin/fcg_get_singer_desc.fcg',
                {
                  'singermid': item.id,
                  'utf8': '1',
                  'outCharset': 'utf-8',
                  'format': 'xml',
                },
              ),
              cancellation: cancellation,
            ),
          );
          cancellation.check();
          if (response.statusCode == 429 || response.statusCode == 503) {
            throw OnlineException(
              OnlineErrorKind.rateLimited,
              retryAt: _retryAt(response.retryAfter),
            );
          }
          if (response.statusCode != 200) {
            throw const OnlineException(OnlineErrorKind.rejected);
          }
          return parseQqArtistBiography(response.body);
        },
      );
      cancellation.check();
      if (biography.isNotEmpty) {
        return QqCatalogMetadata(description: biography);
      }
    }
    // The wiki is a second source only after a successful empty biography.
    // Refusals, cooldowns and transport failures never trigger another read.
    return _coordinator.runOptional(
      cancellation: cancellation,
      request: () async {
        final root = await _json(
          QqHttpRequest(
            uri: _musicUri,
            cancellation: cancellation,
            userAgent: qqWebUserAgent,
            jsonBody: {
              'comm': {
                ...qqWebComm(),
                if (item.kind == QqSearchKind.singer) ...{
                  'ct': 11,
                  'cv': 20080000,
                  'v': 20080000,
                },
              },
              'req_1': {
                'module': rpc.module,
                'method': rpc.method,
                'param': rpc.params,
              },
            },
          ),
          publicCatalog: true,
        );
        cancellation.check();
        final block = qqObject(root['req_1']);
        _checkCode(block, catalogLevel: QqRpcLevel.module);
        final data = qqObject(block['data']);
        for (final field in ['code', 'subcode']) {
          if (data.containsKey(field)) {
            _checkCode(data, field: field, catalogLevel: QqRpcLevel.payload);
          }
        }
        final meta = data['meta'];
        if (meta is Map && (qqInt(meta['is_filter']) ?? 0) < 0) {
          throw const OnlineException(OnlineErrorKind.rejected);
        }
        return parseQqCatalogMetadata(item.kind, data);
      },
    );
  }

  final LyricDiskCache? lyricDiskCache;

  /// Anonymous optional metadata: comments never receive account credentials.
  Future<QqTrackCommentPage> trackComments(
    QqTrack track, {
    int page = 1,
    QqTrackCommentSort sort = QqTrackCommentSort.latest,
    required PcmCancellation cancellation,
  }) async {
    cancellation.check();
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    if (!validQqMid(track.mid) || track.mid == '0' || page < 1 || page > 500) {
      throw ArgumentError('Invalid comment identity or page');
    }
    var songId = track.songId;
    if (songId == null || songId <= 0) {
      // Resolve by exact MID; a title search could select another recording.
      final detail = await _coordinator.runOptional(
        cancellation: cancellation,
        request: () async {
          final data = await _module(
            'music.pf_song_detail_svr',
            'get_song_detail_yqq',
            {'song_mid': track.mid, 'song_type': track.songType, 'song_id': 0},
            cancellation: cancellation,
          );
          cancellation.check();
          return parseQqSongDetail(data, expectedMid: track.mid);
        },
      );
      if (!track.matchesDetail(detail)) {
        throw const OnlineException(OnlineErrorKind.malformedResponse);
      }
      songId = detail.songId;
    }
    cancellation.check();
    if (songId == null || songId <= 0) {
      throw const OnlineException(OnlineErrorKind.unsupported);
    }
    final request = qqTrackCommentsRequest(
      songId,
      page: page,
      sort: sort,
      cancellation: cancellation,
    );
    return _coordinator.runOptional(
      cancellation: cancellation,
      request: () async {
        final root = await _json(request, publicCatalog: true);
        cancellation.check();
        if (sort == QqTrackCommentSort.hot) {
          _checkCode(qqObject(root['req']), catalogLevel: QqRpcLevel.module);
        }
        return parseQqTrackCommentPage(root, page, sort: sort);
      },
    );
  }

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
    bool manualRetry = false,
    bool Function(Uri)? isRejected,
    PlaybackDeadlines? deadlines,
  }) => _checked(
    track,
    quality,
    cancellation,
    trace: trace,
    manualRetry: manualRetry,
    isRejected: isRejected,
    deadlines: deadlines,
  );

  void _validatePlaybackTrack(QqTrack track) {
    if (!validQqMid(track.mid) ||
        track.songType < 0 ||
        (track.mediaMid != null && !validQqMid(track.mediaMid!))) {
      throw ArgumentError('Invalid song identity');
    }
  }

  Future<List<Uri>> _publicPlayback(
    QqTrack track,
    OnlineQuality quality, {
    PcmCancellation? speculative,
    bool manualRetry = false,
    bool Function(Uri)? isRejected,
  }) async {
    final ticket = await _coordinator.run(
      jsonEncode([
        'url',
        track.mid,
        track.mediaMid,
        track.songType,
        quality.name,
      ]),
      ttl: const Duration(seconds: 30),
      speculative: speculative,
      refresh: manualRetry,
      retrySoftFailure: manualRetry,
      request: () async {
        final data = await _module(
          'music.vkey.GetVkey',
          'UrlGetVkey',
          qqPlaybackParameters(track, quality, guid: _guid, accountId: '0'),
          mobile: true,
          cancellation: speculative,
        );
        // Cache the valid ticket independently of this playback's exclusions.
        qqPlaybackCandidates(data, track, quality);
        return data;
      },
    );
    return qqPlaybackCandidates(ticket, track, quality, isRejected: isRejected);
  }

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
    bool manualRetry = false,
    bool Function(Uri)? isRejected,
    PlaybackDeadlines? deadlines,
  }) async {
    _validatePlaybackTrack(track);
    cancellation.check();
    if (_closed) throw const OnlineException(OnlineErrorKind.closed);
    final speculative = budget != null;
    if (speculative &&
        ((track.durationMs ?? 0) <= 0 || track.mediaMid == null)) {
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
    var accepted = false;
    void watch(QqSessionSnapshot? value) {
      if (sessions == null || value == null) return;
      session = value;
      if (!sessions.isCurrent(value)) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
      subscription ??= sessions.changes.listen((_) {
        // In-flight requests require the exact credential. Once handed to the
        // player, the audio stream can outlive renewal within the same login.
        if (sessions.isCurrent(value)) return;
        if (!accepted || !sessions.isSameLogin(value)) owner.cancel();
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

    ControlledAudioInput? input;
    void Function()? cancelTimeout;
    var timedOut = false;
    final failures = LxSelectionFailures();
    void failed(OnlineException error) =>
        failures.record(error, source: DiagnosticSource.qq);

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
      final requestedQuality = quality;
      final original = track;
      Future<QqTrack?> exactDetail() async {
        try {
          final extra = await work.until(
            publicDetail(
              original.mid,
              songType: original.songType,
            ).timeout(const Duration(seconds: 5)),
          );
          check();
          return original.matchesDetail(extra) ? extra : null;
        } on TimeoutException {
          return null;
        } on OnlineException catch (e) {
          if (e.kind != OnlineErrorKind.transport &&
              e.kind != OnlineErrorKind.malformedResponse &&
              e.kind != OnlineErrorKind.unavailable) {
            rethrow;
          }
          return null;
        }
      }

      late final detail = exactDetail();
      // Sparse lower-tier hints cannot establish a ceiling. Check the exact
      // recording before selecting a file; preloads keep their bounded budget.
      final onlyLowerHints =
          !track.qualityCatalogKnown &&
          track.qualitySizes.entries.any((e) => e.value > 0) &&
          !track.qualitySizes.entries.any(
            (e) => e.value > 0 && e.key.index >= quality.index,
          );
      if (!speculative &&
          (track.mediaMid == null ||
              (track.durationMs ?? 0) <= 0 ||
              onlyLowerHints)) {
        final extra = await detail;
        if (extra != null) track = track.withDetail(extra);
      }
      if (initial != null && !sessions!.isCurrent(initial)) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
      // A lookup to select the file or tier must not silently replace valid
      // list timing. Each channel tries the original recording first.
      final originalMs = (original.durationMs ?? 0) > 0
          ? original.durationMs!
          : track.durationMs ?? 0;
      if (originalMs <= 0) {
        throw const LxAudioCheckFailure.missingTrackDuration();
      }
      // Detail may have just supplied a complete catalog. Pick an available
      // file before checking account entitlements.
      quality = track.qqPlaybackQuality(quality);
      if (quality != OnlineQuality.standard &&
          initial?.credential != null &&
          account!.monitorMembership) {
        if (!speculative) {
          await work.until(account.refreshMembership());
          if (!sessions!.isCurrent(initial!)) {
            throw const OnlineException(OnlineErrorKind.sessionChanged);
          }
        } else if (account.membership == null) {
          throw const LxPreloadLimit();
        }
      }
      final membershipLimited = account?.membership == false;
      quality = account?.officialQuality(quality) ?? quality;
      final ceiling = quality;
      final qualities = OnlineQuality.values.reversed
          .where(
            (tier) =>
                tier.index <= ceiling.index &&
                (!track.qualityCatalogKnown ||
                    (track.qualitySizes[tier] ?? 0) > 0 ||
                    tier == ceiling),
          )
          .toList();
      // One bound covers ticket requests, both channels, lower tiers and
      // media checks, including selections whose tickets never return audio.
      final timers = deadlines ?? PlaybackDeadlines();
      cancelTimeout = timers.schedule(const Duration(seconds: 15), () {
        timedOut = true;
        work.cancel();
      });
      for (final tier in qualities) {
        quality = tier;
        final seen = <Uri>{};
        bool excluded(Uri url) =>
            seen.contains(url) || isRejected?.call(url) == true;
        for (final web in [false, if (initial?.credential != null) true]) {
          check();
          if (budget != null && !budget.reserveScriptRequest()) {
            throw const LxPreloadLimit();
          }
          late List<Uri> urls;
          try {
            if (initial?.credential == null) {
              watch(initial);
              urls = await work.until(
                _publicPlayback(
                  track,
                  quality,
                  speculative: speculative ? work : null,
                  manualRetry: manualRetry,
                  isRejected: isRejected,
                ),
              );
            } else {
              if (speculative) watch(initial);
              final result = await work.until(
                account!.playbackTicket(
                  track,
                  quality,
                  web: web,
                  observer: work,
                  onVerification: timers.setWaitingForUser,
                  speculative: speculative ? work : null,
                  manualRetry: manualRetry,
                  isRejected: excluded,
                ),
              );
              if (result.session.credential?.accountId !=
                  initial!.credential!.accountId) {
                throw const OnlineException(OnlineErrorKind.sessionChanged);
              }
              if (!speculative) watch(result.session);
              urls = result.candidates;
            }
          } on OnlineException catch (e) {
            check();
            // A repeated URL contributes no new failure or measurement.
            if (e is QqTicketFailure &&
                e.issue == QqTicketIssue.alreadyChecked) {
              continue;
            }
            trace?.record(DiagnosticEvent.qqTicketFailure, {
              if (e is QqTicketFailure)
                DiagnosticField.reason: e.issue
              else
                ...diagnosticFailure(e),
              DiagnosticField.quality: quality,
              DiagnosticField.ticketChannel: web
                  ? QqTicketChannel.web
                  : QqTicketChannel.app,
              DiagnosticField.signedTicket: initial?.credential != null,
            });
            if (e is QqRpcException &&
                e.kind == OnlineErrorKind.operationRejected &&
                e.apiCode == 104003) {
              // Stop this account, but keep selected backups eligible. A
              // previous channel may already have measured a rejected clip.
              failed(
                QqRpcException(
                  OnlineErrorKind.unavailable,
                  httpStatus: e.httpStatus,
                  level: e.level,
                  apiCode: e.apiCode,
                  retryAt: e.retryAt,
                ),
              );
              throw failures.finish();
            }
            // Signed HTTP 5xx transport errors have numeric RPC evidence,
            // but use the same playback policy as other transport failures.
            if (!canTryNextSource(e)) rethrow;
            if (speculative && e.kind != OnlineErrorKind.unavailable) {
              throw const LxPreloadLimit();
            }
            failed(e);
            continue;
          }
          check();
          // A public detail can correct stale list timing once, never use a media
          // measurement as the expected duration. Retry only for this recording.
          var ms = originalMs;
          var revisit = false;
          do {
            revisit = false;
            final mismatches = <Uri, double>{};
            for (final (index, ticket) in urls.indexed) {
              check();
              if (ms == originalMs && !seen.add(ticket)) continue;
              // Each ticket already contains at most six candidates. A shared
              // foreground deadline bounds both channels and any exact-detail
              // correction; an earlier channel must not consume a later one's
              // candidate allowance. Speculative limits remain shared.
              if (budget != null && !budget.reserveMediaCandidate()) {
                throw const LxPreloadLimit();
              }
              final candidate = _QqMediaCandidate(
                ticket,
                owner,
                mediaOpen,
                work: work,
                quality: quality,
                ms: ms,
                signed: initial?.credential != null,
                channel: web ? QqTicketChannel.web : QqTicketChannel.app,
                attempt: index + 1,
                candidates: urls.length,
                trace: trace,
                budget: budget,
                isRejected: isRejected,
              );
              try {
                input = await candidate.open(
                  hasAlternative:
                      index + 1 < urls.length ||
                      !web && initial?.credential != null ||
                      tier != qualities.last,
                );
              } on FixtureMediaException catch (e) {
                check();
                candidate.report(e);
                if (e.kind == FixtureMediaFailure.denied) {
                  failed(
                    LxPlaybackCandidateFailure(
                      const OnlineException(OnlineErrorKind.rejected),
                    ),
                  );
                  continue;
                }
                if (speculative) {
                  throw const OnlineException(
                    OnlineErrorKind.operationRejected,
                  );
                }
                failed(switch (e.kind) {
                  FixtureMediaFailure.range => const LxInconclusiveRange.qq(),
                  FixtureMediaFailure.transport ||
                  FixtureMediaFailure.truncated => const OnlineException(
                    OnlineErrorKind.transport,
                  ),
                  _ => const OnlineException(OnlineErrorKind.unsupportedFormat),
                });
                continue;
              } on OnlineException catch (e) {
                check();
                candidate.report(e);
                // A CDN denial belongs to this provisional URL. Ticket and
                // account refusals never cross this media-only boundary.
                final refusedUrl =
                    e is LxRequestException &&
                        e.reason == LxRequestFailure.mediaAddress ||
                    e.runtimeType == OnlineException &&
                        (e.kind == OnlineErrorKind.operationRejected ||
                            e.kind == OnlineErrorKind.rejected);
                final local = refusedUrl ? LxPlaybackCandidateFailure(e) : e;
                if (!canTryNextSource(local)) rethrow;
                if (speculative &&
                    !(e is LxAudioCheckFailure
                        ? e.provesBadMedia
                        : e.kind == OnlineErrorKind.unavailable ||
                              local is LxPlaybackCandidateFailure)) {
                  throw const LxPreloadLimit();
                }
                if (e case LxAudioCheckFailure(
                  issue: LxAudioCheckIssue.wrongDuration,
                  measuredMs: final measured?,
                )) {
                  mismatches[ticket] = measured;
                }
                failed(local);
                continue;
              }
              check();
              final media = PlaybackMedia(
                ticket,
                resolved: candidate.transport.resolvedMediaUri,
              );
              if (!speculative &&
                  input is ControlledEncodedInput &&
                  !input.seekable &&
                  !(candidate.allowAacPlayback &&
                      input.format == ControlledAudioFormat.m4a)) {
                // Preserve native QQ seek on the inspected CDN. Keep alternate
                // MP4 on the checked response with the MP4 demuxer pinned.
                return OnlineStream(
                  uri: candidate.transport.resolvedMediaUri!,
                  media: media,
                  sourceId: sourceId,
                  requestedQuality: requestedQuality,
                  effectiveQuality: quality,
                  accountStandardOnly: membershipLimited,
                );
              }
              final owned = bindControlledAudioLease(input, release);
              if (owned == null) {
                const error = OnlineException(
                  OnlineErrorKind.unsupportedFormat,
                );
                candidate.inspection?.stage = LxMediaProbeStage.streamBinding;
                candidate.report(error);
                throw error;
              }
              accepted = true;
              return ControlledOnlineStream(
                uri: Uri(
                  scheme: 'motif-controlled',
                  path: 'qq/${++_nextStreamId}',
                ),
                sourceId: sourceId,
                requestedQuality: requestedQuality,
                effectiveQuality: quality,
                accountStandardOnly: membershipLimited,
                input: owned,
                media: media,
                requireSeekable: speculative,
                owner: owner,
              );
            }
            if (!speculative && ms == originalMs && mismatches.isNotEmpty) {
              final extra = await detail;
              final corrected = extra?.durationMs ?? 0;
              if (extra != null &&
                  original.canCorrectDurationFrom(extra) &&
                  corrected > 0 &&
                  corrected != ms) {
                // Reopen only candidates the correction could actually admit.
                // Unrelated clips cannot be admitted by this correction.
                final timing = LxAudioCheck(corrected);
                urls = [
                  for (final entry in mismatches.entries)
                    if (timing.durationMatches(entry.value)) entry.key,
                ];
                ms = corrected;
                revisit = urls.isNotEmpty;
              }
            }
          } while (revisit);
          // All terminal failures leave above. A bad format, malformed range
          // or transport failure on this CDN leaves the next channel eligible.
        }
      }
      throw failures.finish();
    } on PcmCancelled {
      cancellation.check();
      if (_closed) throw const OnlineException(OnlineErrorKind.closed);
      if (session != null && !sessions!.isCurrent(session!)) {
        throw const OnlineException(OnlineErrorKind.sessionChanged);
      }
      if (timedOut) {
        failed(const LxRequestException(LxRequestFailure.timeout));
        throw failures.finish();
      }
      rethrow;
    } finally {
      cancelTimeout?.call();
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
    if (mobile) {
      for (final field in ['code', 'subcode']) {
        if (data.containsKey(field)) _checkCode(data, field: field);
      }
    }
    if (mobile && data['midurlinfo'] is List) {
      for (final row in (data['midurlinfo'] as List).take(10)) {
        if (row is Map && qqBlockingVkeyCodes.contains(qqInt(row['result']))) {
          _checkCode({'code': row['result']});
        }
      }
    }
    return data;
  }

  Future<Map<String, Object?>> _json(
    QqHttpRequest request, {
    bool publicCatalog = false,
  }) async {
    final response = await _transport.send(request);
    Never httpError(OnlineErrorKind kind, {DateTime? retryAt}) {
      if (publicCatalog) {
        throw QqRpcException(
          kind,
          httpStatus: response.statusCode,
          retryAt: retryAt,
        );
      }
      throw OnlineException(kind, retryAt: retryAt);
    }

    if (response.statusCode == 429 || response.statusCode == 503) {
      httpError(
        OnlineErrorKind.rateLimited,
        retryAt: _retryAt(response.retryAfter),
      );
    }
    if ({401, 403}.contains(response.statusCode) ||
        response.statusCode >= 300 && response.statusCode < 400) {
      httpError(OnlineErrorKind.rejected);
    }
    if (response.statusCode != 200) httpError(OnlineErrorKind.transport);
    if (response.body.trimLeft().startsWith('<')) {
      httpError(OnlineErrorKind.rejected);
    }
    Map<String, Object?> root;
    try {
      root = qqObject(jsonDecode(response.body));
    } on FormatException {
      throw const OnlineException(OnlineErrorKind.malformedResponse);
    }
    _checkCode(root, catalogLevel: publicCatalog ? QqRpcLevel.root : null);
    return root;
  }

  void _checkCode(
    Map<String, Object?> value, {
    String field = 'code',
    QqRpcLevel? catalogLevel,
  }) {
    final code = qqInt(value[field]);
    if (code == null) {
      throw const OnlineException(OnlineErrorKind.malformedResponse);
    }
    if (code == 0) return;
    final kind = qqBusinessRateLimitCodes.contains(code)
        ? OnlineErrorKind.rateLimited
        : catalogLevel == null && qqCredentialExpiredCodes.contains(code)
        ? OnlineErrorKind.authenticationRequired
        : OnlineErrorKind.rejected;
    if (catalogLevel != null) {
      throw QqRpcException(kind, level: catalogLevel, apiCode: code);
    }
    throw OnlineException(kind);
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
    _lyrics.clear();
    _coordinator.close();
    _transport.close();
  }

  static String _newGuid() {
    final random = Random.secure();
    return '${random.nextInt(9) + 1}${List.generate(9, (_) => random.nextInt(10)).join()}';
  }
}
