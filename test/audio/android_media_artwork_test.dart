import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:motif/audio/android_media_artwork.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<ui.Image> render(ui.Image? cover, {int sdkInt = 33}) async {
    final result = await renderMediaArtwork(cover, sdkInt: sdkInt);
    expect(result.mimeType, 'image/png');
    final codec = await ui.instantiateImageCodec(result.bytes);
    final frame = await codec.getNextFrame();
    codec.dispose();
    addTearDown(frame.image.dispose);
    return frame.image;
  }

  test('Android 11 through 12L show only the square cover', () async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xffed3020), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final cover = await picture.toImage(32, 32);
    picture.dispose();
    addTearDown(cover.dispose);
    for (final sdk in [30, 31, 32]) {
      final image = await render(cover, sdkInt: sdk);
      expect((image.width, image.height), (256, 256));
      final pixels = (await image.toByteData())!;
      for (final x in [8, 128, 248]) {
        expect(pixels.getUint8((128 * image.width + x) * 4), closeTo(237, 1));
      }
    }
    final fallback = await render(null, sdkInt: 31);
    expect((fallback.width, fallback.height), (256, 256));
    final pixels = (await fallback.toByteData())!;
    int green(int x) => pixels.getUint8((128 * fallback.width + x) * 4 + 1);
    expect(green(145), greaterThan(green(190)));
    expect(green(66), green(190));
  });

  test('the left gradient picks up the right cover color', () async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawColor(const ui.Color(0xffed3020), ui.BlendMode.src);
    final picture = recorder.endRecording();
    final cover = await picture.toImage(32, 32);
    picture.dispose();
    addTearDown(cover.dispose);

    final image = await render(cover);
    expect((image.width, image.height), (512, 256));
    final pixels = (await image.toByteData())!;
    int red(int x) => pixels.getUint8((128 * image.width + x) * 4);
    expect(
      red(10),
      greaterThan(pixels.getUint8((128 * image.width + 10) * 4 + 1)),
    );
    expect(red(10), lessThan(red(210)));
    expect(red(210), lessThan(red(450)));
    expect(red(450), closeTo(237, 1));
  });

  test(
    'without a cover the theme tint and record replace the old art',
    () async {
      final image = await render(null);
      final pixels = (await image.toByteData())!;
      int green(int x) => pixels.getUint8((128 * image.width + x) * 4 + 1);
      expect(green(20), lessThan(green(200)));
      expect(green(400), greaterThan(green(450)));
    },
  );
}
