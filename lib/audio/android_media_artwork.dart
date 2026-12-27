import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:mpv_audio_kit/mpv_audio_kit.dart';

/// The session owns one image for both System UI surfaces. Keep the artwork
/// separate from the buttons, text and timeline that Android draws over it.
class AndroidMediaArtwork {
  AndroidMediaArtwork(this.player);

  final PlayerApi player;
  StreamSubscription<CoverArt?>? _embedded;
  ImageStream? _stream;
  ImageStreamListener? _listener;
  int _generation = 0;

  void show(Uri? catalog, {bool useEmbedded = true}) {
    if (catalog != null) {
      _load(NetworkImage(catalog.toString()));
    } else if (useEmbedded) {
      _embedded = player.stream.coverArt.distinct().listen((cover) {
        _load(cover == null ? null : ResizeImage(cover.image, width: 300));
      });
    } else {
      _load(null);
    }
  }

  void clear() {
    unawaited(_embedded?.cancel());
    _embedded = null;
    _detachImage();
    _generation++;
  }

  void _detachImage() {
    _stream?.removeListener(_listener!);
    _listener = null;
    _stream = null;
  }

  void _load(ImageProvider? provider) {
    _detachImage();
    final generation = ++_generation;
    if (provider == null) {
      unawaited(_publish(null, generation));
      return;
    }
    _stream = provider.resolve(ImageConfiguration.empty);
    _listener = ImageStreamListener(
      (image, _) {
        _detachImage();
        unawaited(_publish(image, generation));
      },
      onError: (error, stack) {
        _detachImage();
        unawaited(_publish(null, generation));
      },
    );
    _stream!.addListener(_listener!);
  }

  Future<void> _publish(ImageInfo? image, int generation) async {
    try {
      final art = await renderMediaArtwork(image?.image);
      if (generation != _generation) return;
      final session = player.state.settings.mediaSession;
      if (session != null) {
        await player.setMediaSession(
          session.copyWith(artwork: MediaSessionArtwork.custom(art)),
        );
      }
    } finally {
      image?.dispose();
    }
  }
}

const _mint = Color(0xff91c8b0);
const _surface = Color(0xff101311);

// Sample a small grid so that a single bright edge cannot set the whole tint.
Future<Color> _tint(ui.Image cover) async {
  final pixels = await cover.toByteData();
  if (pixels == null) return _mint;
  var r = 0, g = 0, b = 0;
  for (var y = 1; y < 16; y += 2) {
    for (var x = 1; x < 16; x += 2) {
      final i =
          ((cover.height * y ~/ 16) * cover.width + cover.width * x ~/ 16) * 4;
      r += pixels.getUint8(i);
      g += pixels.getUint8(i + 1);
      b += pixels.getUint8(i + 2);
    }
  }
  return Color.fromARGB(255, r ~/ 64, g ~/ 64, b ~/ 64);
}

Future<CoverArt> renderMediaArtwork(ui.Image? cover) async {
  const bounds = Rect.fromLTWH(0, 0, 512, 256);
  const right = Rect.fromLTWH(256, 0, 256, 256);
  final tint = cover == null ? _mint : await _tint(cover);
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawColor(tint, BlendMode.src);
  if (cover != null) {
    paintImage(canvas: canvas, rect: right, image: cover, fit: BoxFit.cover);
  } else {
    final disc = Paint()..color = _surface;
    canvas.drawCircle(right.center, 99, disc);
    canvas.drawCircle(right.center, 36, disc..color = _mint);
    canvas.drawCircle(right.center, 8, disc..color = _surface);
  }
  final gradient = ui.Gradient.linear(
    bounds.centerLeft,
    bounds.centerRight,
    [
      Color.lerp(_surface, tint, 0.24)!,
      Color.lerp(_surface, tint, 0.54)!,
      tint.withAlpha(0),
    ],
    [0, 0.5, 0.74],
  );
  canvas.drawRect(bounds, Paint()..shader = gradient);
  final picture = recorder.endRecording();
  final image = await picture.toImage(512, 256);
  picture.dispose();
  final png = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return CoverArt(bytes: png!.buffer.asUint8List(), mimeType: 'image/png');
}
