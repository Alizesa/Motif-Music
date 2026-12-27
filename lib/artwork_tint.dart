import 'dart:ui' show Color, Image;

const artworkMint = Color(0xff91c8b0);

// Sample a small grid so that a single bright edge cannot set the whole tint.
Future<Color> sampleArtworkTint(Image cover) async {
  final pixels = await cover.toByteData();
  if (pixels == null) return artworkMint;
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
