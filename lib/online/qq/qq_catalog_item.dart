enum QqSearchKind {
  song(0, 'song', '单曲'),
  singer(1, 'singer', '歌手'),
  album(2, 'album', '专辑'),
  playlist(3, 'songlist', '歌单');

  const QqSearchKind(this.wireType, this.field, this.label);
  final int wireType;
  final String field;
  final String label;
}

/// A QQ catalog locator. Album and singer MIDs are not song MIDs; a playlist
/// uses its numeric disstid. Only resolved song rows may enter playback.
class QqCatalogItem {
  static Uri albumArtwork(String mid) =>
      Uri.https('y.gtimg.cn', '/music/photo_new/T002R300x300M000$mid.jpg');

  const QqCatalogItem(
    this.kind,
    this.id,
    this.title, {
    this.subtitle = '',
    this.cover,
    this.description = '',
    this.publishDate,
  });
  final QqSearchKind kind;
  final String id, title, subtitle;
  final Uri? cover;
  final String description;
  final String? publishDate;
  Uri? get artwork =>
      cover ??
      switch (kind) {
        QqSearchKind.singer => Uri.https(
          'y.gtimg.cn',
          '/music/photo_new/T001R300x300M000$id.jpg',
        ),
        QqSearchKind.album => albumArtwork(id),
        _ => null,
      };
}
