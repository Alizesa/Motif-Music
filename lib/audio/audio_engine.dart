import 'package:flutter/foundation.dart';

import 'controlled_pcm.dart';
import 'controlled_encoded.dart';

/// Shared octave centers for the engine and the user-facing equalizer.
const equalizerCentersHz = <double>[
  31,
  63,
  125,
  250,
  500,
  1000,
  2000,
  4000,
  8000,
  16000,
];

@immutable
class AudioTrack {
  const AudioTrack({
    required this.uri,
    required this.title,
    this.artist,
    this.album,
    this.artwork,
    this.start,
    this.isCatalogStream = false,
  });

  final String uri;
  final String title;
  final String? artist;
  final String? album;
  final Uri? artwork;
  final Duration? start;

  /// Use the catalog's metadata for this stream even if the file has tags.
  final bool isCatalogStream;
}

@immutable
class AudioQueueSnapshot {
  const AudioQueueSnapshot({required this.tracks, required this.currentIndex});

  static const empty = AudioQueueSnapshot(tracks: [], currentIndex: 0);

  final List<AudioTrack> tracks;
  final int currentIndex;

  AudioTrack? get currentTrack =>
      currentIndex >= 0 && currentIndex < tracks.length
      ? tracks[currentIndex]
      : null;
}

abstract interface class AudioEngine {
  Stream<bool> get playWhenReady;
  Stream<Duration> get position;
  Stream<Duration> get duration;
  Stream<bool> get completed;
  Stream<AudioQueueSnapshot> get queue;
  Stream<String> get errors;

  Future<void> openQueue(List<AudioTrack> tracks);
  Future<void> play();
  Future<void> pause();
  Future<bool> next();
  Future<bool> previous();
  Future<void> seek(Duration position);
  Future<void> setVolume(double percent);
  Future<void> setEqualizer(List<double> gainsDb);
  Future<void> setPreamp(double gainDb);
  Future<void> dispose();
}

typedef PlaybackBuffer = ({
  bool playing,
  bool waiting,
  Duration bufferedThrough,
  Duration duration,
});

/// Optional decoder evidence. A player without buffer information must not
/// start speculative network work on behalf of the currently playing track.
abstract interface class BufferedAudioEngine {
  PlaybackBuffer get playbackBuffer;
  Stream<bool> get waitingForPlaybackBuffer;
}

/// Optional position snapshot for background checks between progress events.
abstract interface class LiveBufferedAudioEngine
    implements BufferedAudioEngine {
  Duration get playbackPosition;
}

enum AudioQueueNavigation { next, previous }

/// Optional bridge for native media keys when the application owns the queue.
abstract interface class ApplicationQueueAudioEngine {
  Stream<AudioQueueNavigation> get navigationRequests;
  void useApplicationQueueNavigation(bool enabled);
}

/// The internal identity survives replacement of the PCM segment on seek.
abstract interface class ControlledPcmAudioEngine {
  Future<void> openControlledPcm(
    ControlledPcmInput input, {
    required String title,
    Duration? start,
    String? artist,
    String? album,
    Uri? artwork,
    String? identity,
    PcmCancellation? cancellation,
    PcmCancellation? opening,
  });
}

abstract interface class ControlledEncodedAudioEngine {
  Future<void> openControlledEncoded(
    ControlledEncodedInput input, {
    required String title,
    Duration? start,
    String? artist,
    String? album,
    Uri? artwork,
    required String identity,
    PcmCancellation? cancellation,
    PcmCancellation? opening,
  });
}
