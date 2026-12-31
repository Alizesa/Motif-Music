import 'dart:convert';
import 'dart:typed_data';

import '../../audio/controlled_pcm.dart';
import 'lx_script_file.dart';
import 'lx_source_remote.dart';

/// A repository and an asset family, independent of a versioned download URL.
final class LxGitHubSource {
  const LxGitHubSource({
    required this.owner,
    required this.repository,
    required this.tag,
    required this.asset,
    this.assetId,
  });

  final String owner;
  final String repository;
  final String tag;
  final String asset;
  final int? assetId;

  bool sameAssetFamily(LxGitHubSource other) =>
      owner.toLowerCase() == other.owner.toLowerCase() &&
      repository.toLowerCase() == other.repository.toLowerCase() &&
      (asset == other.asset ||
          _assetFamily(asset, tag) == _assetFamily(other.asset, other.tag));

  Uri get uri => Uri(
    scheme: 'https',
    host: 'github.com',
    pathSegments: [owner, repository, 'releases', 'download', tag, asset],
  );

  static LxGitHubSource? fromUri(Uri? uri) {
    if (uri == null || uri.host != 'github.com' || uri.userInfo.isNotEmpty) {
      return null;
    }
    final p = uri.pathSegments;
    if (p.length != 6 ||
        p[2] != 'releases' ||
        p[3] != 'download' ||
        p.any((part) => part.isEmpty) ||
        !p[5].toLowerCase().endsWith('.js')) {
      return null;
    }
    return LxGitHubSource(
      owner: p[0],
      repository: p[1],
      tag: p[4],
      asset: p[5],
    );
  }

  Map<String, Object?> toJson() => {
    'url': uri.toString(),
    if (assetId != null) 'assetId': assetId,
  };

  static LxGitHubSource fromJson(Object? value) {
    if (value is! Map || value['url'] is! String) {
      throw const FormatException('GitHub source');
    }
    final source = fromUri(parseLxSourceUri(value['url'] as String));
    if (source == null ||
        (value['assetId'] != null &&
            (value['assetId'] is! int || (value['assetId'] as int) <= 0))) {
      throw const FormatException('GitHub asset');
    }
    return LxGitHubSource(
      owner: source.owner,
      repository: source.repository,
      tag: source.tag,
      asset: source.asset,
      assetId: value['assetId'] as int?,
    );
  }
}

final class LxRemoteScript {
  const LxRemoteScript(this.bytes, this.origin, this.github);
  final Uint8List bytes;
  final Uri origin;
  final LxGitHubSource? github;
}

final class LxGitHubReleaseClient {
  const LxGitHubReleaseClient(this.fetch);
  final LxSourceFetch fetch;

  Future<LxRemoteScript> download(Uri uri, PcmCancellation cancellation) async {
    final direct = LxGitHubSource.fromUri(uri);
    if (direct != null) {
      var source = direct;
      try {
        final release = await _release(
          direct.owner,
          direct.repository,
          direct.tag,
          cancellation,
        );
        source = _select(release, asset: direct.asset);
      } on LxSourceRemoteError {
        // A direct download remains usable when the metadata API is unavailable.
        // Without an ID, the next update must verify the asset bytes once.
        cancellation.check();
      }
      return LxRemoteScript(await _script(uri, cancellation), uri, source);
    }
    final p = uri.pathSegments;
    if (uri.host != 'github.com' || p.length < 3 || p[2] != 'releases') {
      return LxRemoteScript(await _script(uri, cancellation), uri, null);
    }
    // Release pages are metadata entry points, never JavaScript documents.
    final String? tag;
    String? asset;
    if (p.length == 3 || p.length == 4 && p[3] == 'latest') {
      tag = null;
    } else if (p.length == 5 && p[3] == 'tag') {
      tag = p[4];
    } else if (p.length == 6 && p[3] == 'latest' && p[4] == 'download') {
      tag = null;
      asset = p[5];
    } else {
      throw const LxSourceRemoteError('无法识别此 Release 地址，请使用 .js 资产下载地址。');
    }
    final release = await _release(p[0], p[1], tag, cancellation);
    final selected = _select(release, asset: asset);
    return LxRemoteScript(
      await _script(selected.uri, cancellation),
      selected.uri,
      selected,
    );
  }

  Future<LxRemoteScript?> update(
    LxGitHubSource source,
    PcmCancellation cancellation,
  ) async {
    final release = await _release(
      source.owner,
      source.repository,
      null,
      cancellation,
    );
    final tag = release['tag_name'] as String;
    final order = compareLxVersions(tag, source.tag);
    if (tag != source.tag && order != null && order <= 0) return null;
    final selected = _select(release, previous: source);
    if (selected.tag == source.tag &&
        source.assetId != null &&
        source.assetId == selected.assetId) {
      return null;
    }
    return LxRemoteScript(
      await _script(selected.uri, cancellation),
      selected.uri,
      selected,
    );
  }

  Future<Uint8List> _script(Uri uri, PcmCancellation cancellation) =>
      fetch(uri, cancellation: cancellation, maximum: lxScriptLimit);

  Future<Map<String, Object?>> _release(
    String owner,
    String repository,
    String? tag,
    PcmCancellation cancellation,
  ) async {
    final uri = Uri(
      scheme: 'https',
      host: 'api.github.com',
      pathSegments: [
        'repos',
        owner,
        repository,
        'releases',
        if (tag == null) 'latest' else ...['tags', tag],
      ],
    );
    final bytes = await fetch(
      uri,
      cancellation: cancellation,
      maximum: 1024 * 1024,
      accept: 'application/vnd.github+json',
    );
    try {
      final value = jsonDecode(utf8.decode(bytes));
      if (value is! Map<String, Object?> ||
          value['tag_name'] is! String ||
          (value['tag_name'] as String).isEmpty ||
          tag != null && value['tag_name'] != tag ||
          value['assets'] is! List ||
          value['draft'] != false ||
          tag == null && value['prerelease'] != false) {
        throw const FormatException('GitHub release');
      }
      return {...value, '_owner': owner, '_repository': repository};
    } on FormatException {
      throw const LxSourceRemoteError('无法读取 GitHub Release 信息。');
    }
  }

  LxGitHubSource _select(
    Map<String, Object?> release, {
    String? asset,
    LxGitHubSource? previous,
  }) {
    final assets = <LxGitHubSource>[];
    for (final entry in release['assets'] as List) {
      if (entry is! Map ||
          entry['name'] is! String ||
          !(entry['name'] as String).toLowerCase().endsWith('.js') ||
          entry['state'] != 'uploaded' ||
          entry['id'] is! int ||
          (entry['id'] as int) <= 0 ||
          entry['size'] is! int ||
          (entry['size'] as int) <= 0 ||
          (entry['size'] as int) > lxScriptLimit ||
          entry['browser_download_url'] is! String) {
        continue;
      }
      final uri = Uri.tryParse(entry['browser_download_url'] as String);
      final source = LxGitHubSource.fromUri(uri);
      if (source == null ||
          uri!.scheme != 'https' ||
          source.owner.toLowerCase() !=
              (release['_owner'] as String).toLowerCase() ||
          source.repository.toLowerCase() !=
              (release['_repository'] as String).toLowerCase() ||
          source.tag != release['tag_name'] ||
          source.asset != entry['name']) {
        continue;
      }
      assets.add(
        LxGitHubSource(
          owner: source.owner,
          repository: source.repository,
          tag: source.tag,
          asset: source.asset,
          assetId: entry['id'] as int,
        ),
      );
    }
    final name = asset ?? previous?.asset;
    var matches = name == null
        ? assets
        : assets.where((item) => item.asset == name).toList();
    if (matches.isEmpty && previous != null) {
      final family = _assetFamily(previous.asset, previous.tag);
      matches = assets
          .where((item) => _assetFamily(item.asset, item.tag) == family)
          .toList();
    }
    if (matches.length != 1) {
      throw LxSourceRemoteError(
        matches.isEmpty
            ? '未找到匹配的 .js 资产，请检查 Release 下载地址。'
            : '有多个匹配的 .js 资产，请使用具体资产下载地址。',
      );
    }
    return matches.single;
  }
}

String _assetFamily(String asset, String tag) {
  final version = tag.replaceFirst(RegExp(r'^[vV]'), '');
  if (version.isEmpty) return asset;
  // Only replace a release's own tag, keeping distinct assets in one repo apart.
  return asset
      .replaceAll('v$version', '{version}')
      .replaceAll('V$version', '{version}')
      .replaceAll(version, '{version}');
}

/// Comparable numeric/semver-like versions only; arbitrary tags stay opaque.
int? compareLxVersions(String a, String b) {
  final pattern = RegExp(
    r'^[vV]?(\d+(?:[._-]\d+)*)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$',
  );
  final left = pattern.firstMatch(a.trim());
  final right = pattern.firstMatch(b.trim());
  if (left == null || right == null) return null;
  final x = left[1]!.split(RegExp(r'[._-]')).map(int.parse).toList();
  final y = right[1]!.split(RegExp(r'[._-]')).map(int.parse).toList();
  for (var i = 0; i < x.length || i < y.length; i++) {
    final order = (i < x.length ? x[i] : 0).compareTo(i < y.length ? y[i] : 0);
    if (order != 0) return order;
  }
  final xp = left[2];
  final yp = right[2];
  if (xp == yp) return 0;
  if (xp == null) return 1;
  if (yp == null) return -1;
  final xs = xp.split('.');
  final ys = yp.split('.');
  for (var i = 0; i < xs.length && i < ys.length; i++) {
    final xn = int.tryParse(xs[i]);
    final yn = int.tryParse(ys[i]);
    final order = xn != null && yn != null
        ? xn.compareTo(yn)
        : xn != null
        ? -1
        : yn != null
        ? 1
        : xs[i].compareTo(ys[i]);
    if (order != 0) return order;
  }
  return xs.length.compareTo(ys.length);
}
