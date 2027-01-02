import '../../audio/controlled_pcm.dart';
import '../../diagnostics/diagnostic_recorder.dart';
import '../../library/domain/audio_quality.dart';
import '../lx/lx_preload_budget.dart';
import '../qq/qq_track.dart';
import 'playback_deadlines.dart';

/// These are requested source tiers, not measurements of the returned audio.
enum OnlineQuality {
  standard('128k'),
  high('320k'),
  lossless('flac'),
  hiRes('flac24bit');

  const OnlineQuality(this.lxValue);
  final String lxValue;

  String get label => switch (this) {
    standard => '标准',
    high => '高音质',
    lossless => '无损',
    hiRes => 'Hi-Res',
  };
}

/// The player identity of a controlled input is new on every open. Keep the
/// actual media identities opaque so a replacement cannot replay the same
/// failed URL or redirect target. Never serialize these into a session or log.
final class PlaybackMedia {
  PlaybackMedia(Uri address, {Uri? resolved}) : _urls = {address, ?resolved};

  final Set<Uri> _urls;
  bool contains(Uri url) => _urls.contains(url);
  bool matches(bool Function(Uri) test) => _urls.any(test);
}

class OnlineStream {
  OnlineStream({
    required this.uri,
    required this.sourceId,
    required this.requestedQuality,
    this.reportedQuality,
    this.accountStandardOnly = false,
    this.media,
    OnlineQuality? effectiveQuality,
  }) : effectiveQuality = effectiveQuality ?? requestedQuality;

  final Uri uri;
  final String sourceId;
  final OnlineQuality requestedQuality;
  final OnlineQuality effectiveQuality;
  final bool accountStandardOnly;
  final AudioQuality? reportedQuality;
  final PlaybackMedia? media;

  /// Keep the global preference distinct from the actual per-source request.
  OnlineStream forPreference(OnlineQuality value) => value == requestedQuality
      ? this
      : OnlineStream(
          uri: uri,
          sourceId: sourceId,
          requestedQuality: value,
          effectiveQuality: effectiveQuality,
          reportedQuality: reportedQuality,
          accountStandardOnly: accountStandardOnly,
          media: media,
        );
}

/// The URI is only a player identity. The external URL remains in the host's
/// transport. Revoking the source cancels the input and any active read.
final class ControlledOnlineStream extends OnlineStream {
  ControlledOnlineStream({
    required super.uri,
    required super.sourceId,
    required super.requestedQuality,
    required this.input,
    required this.owner,
    super.reportedQuality,
    super.effectiveQuality,
    super.accountStandardOnly,
    super.media,
    this.requireSeekable = false,
  });

  final ControlledAudioInput input;
  final PcmCancellation owner;

  /// Some native-playable URLs must not lose seek support on a warm hit.
  final bool requireSeekable;
  @override
  ControlledOnlineStream forPreference(OnlineQuality value) =>
      value == requestedQuality
      ? this
      : ControlledOnlineStream(
          uri: uri,
          sourceId: sourceId,
          requestedQuality: value,
          effectiveQuality: effectiveQuality,
          reportedQuality: reportedQuality,
          accountStandardOnly: accountStandardOnly,
          media: media,
          input: input,
          owner: owner,
          requireSeekable: requireSeekable,
        );
}

abstract interface class PlaybackUrlResolver {
  String get sourceId;

  Future<OnlineStream> resolve(QqTrack track, OnlineQuality quality);

  void close();
}

abstract interface class CancellablePlaybackSource
    implements PlaybackUrlResolver {
  Future<OnlineStream> resolveCancellable(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    DiagnosticTrace? trace,
  });
}

/// Explicit playback retries may refresh provisional addresses without
/// bypassing account, authorization or rate-limit protection.
abstract interface class RetryablePlaybackSource
    implements CancellablePlaybackSource {
  @override
  Future<OnlineStream> resolveCancellable(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    DiagnosticTrace? trace,
    bool manualRetry = false,
    bool Function(Uri)? isRejected,
    PlaybackDeadlines? deadlines,
  });
}

/// A provider that can prepare checked audio without opening a player, a
/// verification page or another user interaction.
abstract interface class PreloadPlaybackSource implements PlaybackUrlResolver {
  Future<ControlledOnlineStream> preload(
    QqTrack track,
    OnlineQuality quality,
    PcmCancellation cancellation, {
    required LxPreloadBudget budget,
    DiagnosticTrace? trace,
  });
}

Uri? parsePlaybackUri(Object? value) {
  if (value is! String ||
      value.isEmpty ||
      value.length > 2048 ||
      RegExp(r'[\x00-\x20\x7f]').hasMatch(value)) {
    return null;
  }
  final uri = Uri.tryParse(value);
  if (uri == null ||
      !{'http', 'https'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    return null;
  }
  return uri;
}
