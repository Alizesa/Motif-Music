/// Only a declared MIME family: the reader must still validate the bytes.
enum LxDeclaredMediaType {
  missing,
  mpeg,
  flac,
  wave,
  binary,
  mp4,
  aac,
  ogg,
  text,
  json,
  otherAudio,
  other,
}

LxDeclaredMediaType lxDeclaredMediaType(String? normalized) =>
    switch (normalized) {
      null => LxDeclaredMediaType.missing,
      'audio/mpeg' ||
      'audio/mp3' ||
      'audio/x-mpeg' ||
      'audio/x-mp3' => LxDeclaredMediaType.mpeg,
      'audio/flac' || 'audio/x-flac' => LxDeclaredMediaType.flac,
      'audio/wav' ||
      'audio/wave' ||
      'audio/x-wav' ||
      'audio/vnd.wave' => LxDeclaredMediaType.wave,
      'application/octet-stream' ||
      'binary/octet-stream' => LxDeclaredMediaType.binary,
      'audio/mp4' ||
      'audio/m4a' ||
      'audio/mp4a-latm' ||
      'video/mp4' ||
      'audio/x-m4a' => LxDeclaredMediaType.mp4,
      'audio/aac' ||
      'audio/x-aac' ||
      'audio/aacp' ||
      'audio/aac-adts' => LxDeclaredMediaType.aac,
      'audio/ogg' || 'application/ogg' => LxDeclaredMediaType.ogg,
      'application/json' => LxDeclaredMediaType.json,
      String v when v.startsWith('text/') => LxDeclaredMediaType.text,
      String v when v.startsWith('audio/') => LxDeclaredMediaType.otherAudio,
      _ => LxDeclaredMediaType.other,
    };
