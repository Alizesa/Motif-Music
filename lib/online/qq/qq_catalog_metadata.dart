import 'package:xml/xml.dart';

import '../domain/online_error.dart';
import 'qq_catalog_collection.dart';
import 'qq_catalog_item.dart';
import 'qq_request_protocol.dart';
import 'qq_response_parser.dart';

class QqCatalogMetadata {
  const QqCatalogMetadata({this.description = '', this.publishDate});

  final String description;
  final String? publishDate;
}

QqCollectionRpc qqCatalogMetadataRpc(QqCatalogItem item) {
  if (!validQqMid(item.id) || item.id == '0') {
    throw ArgumentError('Invalid catalog identity');
  }
  return switch (item.kind) {
    QqSearchKind.album => (
      module: 'music.musichallAlbum.AlbumInfoServer',
      method: 'GetAlbumDetail',
      params: {'albumMid': item.id},
    ),
    QqSearchKind.singer => (
      module: 'music.UnifiedHomepage.UnifiedHomepageSrv',
      method: 'GetHomepageTabDetail',
      params: {
        'SingerMid': item.id,
        'IsQueryTabDetail': 1,
        'TabID': 'wiki',
        'PageNum': 0,
        'PageSize': 10,
        'Order': 0,
      },
    ),
    _ => throw ArgumentError('Metadata comes from the playlist page'),
  };
}

QqCatalogMetadata parseQqCatalogMetadata(
  QqSearchKind kind,
  Map<String, Object?> data,
) {
  if (kind == QqSearchKind.album) {
    final basic = data['basicInfo'];
    return QqCatalogMetadata(
      description: basic is Map ? qqDescription(basic['desc']) ?? '' : '',
      publishDate: basic is Map ? qqText(basic['publishDate']) : null,
    );
  }
  if (kind != QqSearchKind.singer) {
    throw ArgumentError('Expected album or singer metadata');
  }
  final tab = data['IntroductionTab'];
  final sections = tab is Map ? tab['List'] : null;
  final paragraphs = <String>[];
  if (sections is List) {
    for (final section in sections) {
      final entries = section is Map ? section['SingerInfoList'] : null;
      if (entries is! List) continue;
      for (final entry in entries) {
        if (entry is Map) {
          final content = qqDescription(entry['Content']);
          if (content != null) paragraphs.add(content);
        }
      }
    }
  }
  return QqCatalogMetadata(description: paragraphs.join('\n\n'));
}

/// Mirrors MusicOne's biography sections, including basic and group members.
String parseQqArtistBiography(String source) {
  if (source.toUpperCase().contains('<!DOCTYPE')) {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final XmlDocument document;
  try {
    document = XmlDocument.parse(source);
  } on XmlException {
    throw const OnlineException(OnlineErrorKind.malformedResponse);
  }
  final code = document.findAllElements('code').firstOrNull?.innerText.trim();
  if (code != '0') {
    throw OnlineException(
      qqBusinessRateLimitCodes.contains(qqInt(code))
          ? OnlineErrorKind.rateLimited
          : OnlineErrorKind.rejected,
    );
  }
  final info = document.findAllElements('info').firstOrNull;
  if (info == null) return '';
  String fields(XmlElement element) => element.childElements
      .where((child) => child.name.local == 'item')
      .map((item) {
        final key =
            item.findAllElements('key').firstOrNull?.innerText.trim() ?? '';
        final value =
            item.findAllElements('value').firstOrNull?.innerText.trim() ?? '';
        return key.isEmpty ? value : '$key：$value';
      })
      .where((text) => text.isNotEmpty)
      .join('\n\n');
  return info.childElements
      .map((section) {
        switch (section.name.local) {
          case 'id':
            return '';
          case 'basic':
            final body = fields(section);
            return body.isEmpty ? '' : '基本资料\n\n$body';
          case 'group':
            final body = section.childElements
                .map(fields)
                .where((text) => text.isNotEmpty)
                .join('\n\n');
            return body.isEmpty ? '' : '成员资料\n\n$body';
          default:
            return qqDescription(section.innerText) ?? '';
        }
      })
      .where((text) => text.isNotEmpty)
      .join('\n\n');
}
