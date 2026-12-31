import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../domain/playback_source.dart';
import 'lx_script_file.dart';
import 'lx_music_platform.dart';
import 'lx_source_remote.dart';
import 'lx_github_release.dart';
import 'lx_url_cache.dart';

export 'lx_script_file.dart' show readLxScript;

const lxSourceCountLimit = 12;
final _digestPattern = RegExp(r'^[0-9a-f]{64}$');
final _idPattern = RegExp(r'^lx-[0-9a-f]{32}$');
const _metadataLimits = {
  'name': 256,
  'description': 2048,
  'version': 128,
  'author': 256,
  'homepage': 2048,
  'id': 256,
  'updateUrl': 2048,
};

final class LxScriptDocument {
  LxScriptDocument._(this.bytes, this.digest, this.info, this.identity);

  final Uint8List bytes;
  final String digest;
  final Map<String, String> info;
  // Keep the complete bounded header values for identity, before display limits.
  final Map<String, String> identity;

  factory LxScriptDocument.parse(Uint8List bytes) {
    checkLxScriptSize(bytes.length);
    return LxScriptDocument._parseOwned(Uint8List.fromList(bytes));
  }

  /// Hash and strictly decode larger bundles off the UI isolate. The worker
  /// receives its own source bytes; keep the original bytes for integrity.
  static Future<LxScriptDocument> verify(Uint8List bytes) async {
    if (bytes.length < 512 * 1024) return LxScriptDocument.parse(bytes);
    checkLxScriptSize(bytes.length);
    return Isolate.run(() => LxScriptDocument._parseOwned(bytes));
  }

  factory LxScriptDocument._parseOwned(Uint8List bytes) {
    final script = utf8.decode(bytes);
    final end = script.indexOf('*/');
    if (!script.startsWith('/*') || end < 2 || end > 8192) {
      throw const FormatException('LX script header');
    }
    final info = <String, String>{
      for (final key in _metadataLimits.keys) key: '',
    };
    final identity = <String, String>{};
    for (final line in script.substring(0, end).split('\n')) {
      final match = RegExp(r'^\s*\*\s*@(\w+)[ \t]+(.*)$')
          .firstMatch(line.trimRight());
      if (match == null) continue;
      final key = match[1]!;
      final limit = _metadataLimits[key];
      if (limit == null) continue;
      final value = match[2]!.trim();
      identity[key] = value;
      final chars = value.runes.take(limit).toList();
      info[key] =
          String.fromCharCodes(chars) + (value.runes.length > limit ? '…' : '');
    }
    if (info['name']!.isEmpty) info['name'] = '自定义音源';
    return LxScriptDocument._(
      bytes,
      sha256.convert(bytes).toString(),
      Map.unmodifiable(info),
      Map.unmodifiable(identity),
    );
  }
}

final class LxStoredSource {
  LxStoredSource({
    required this.id,
    required this.digest,
    required this.info,
    required this.identity,
    required this.version,
    required this.enabled,
    required this.capabilities,
    this.needsProbe = false,
    this.platform,
    this.origin,
    this.github,
    this.autoUpdate = true,
  });

  factory LxStoredSource.newScript(
    LxScriptDocument document,
    LxMusicCapabilities capabilities, {
    LxStoredSource? previous,
    Uri? origin,
    LxGitHubSource? github,
    bool preserveRemote = true,
  }) {
    final random = Random.secure();
    final id =
        previous?.id ??
        'lx-${List.generate(16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
    return LxStoredSource(
      id: id,
      digest: document.digest,
      info: document.info,
      identity: document.identity,
      version: (previous?.version ?? 0) + 1,
      enabled: previous?.enabled ?? true,
      capabilities: capabilities,
      platform: previous?.platform,
      origin: origin ?? (preserveRemote ? previous?.origin : null),
      github:
          github ??
          (origin == null && preserveRemote ? previous?.github : null),
      autoUpdate: previous?.autoUpdate ?? true,
    );
  }

  final String id;
  final String digest;
  final Map<String, String> info;
  final Map<String, String> identity;
  final int version;
  final bool enabled;
  final LxMusicCapabilities capabilities;
  final bool needsProbe;
  final Uri? origin;
  final LxGitHubSource? github;
  final bool autoUpdate;
  LxGitHubSource? get releaseSource => github ?? LxGitHubSource.fromUri(origin);

  /// Null means automatic. An explicit pin must never widen to other channels.
  final LxPlatform? platform;
  Set<OnlineQuality> get qualities => platform == null
      ? capabilities.qualities
      : capabilities.byPlatform[platform] ?? const {};
  bool supports(LxPlatform channel, OnlineQuality quality) =>
      (platform == null || channel == platform) &&
      capabilities.supports(channel, quality);

  String get name {
    final label = info['name']!
        .replaceAll(RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'), '')
        .trim();
    return label.isEmpty ? '自定义音源' : label;
  }

  LxStoredSource configure({
    required bool enabled,
    required LxMusicCapabilities capabilities,
    required LxPlatform? platform,
    bool needsProbe = false,
    bool bumpVersion = true,
  }) => LxStoredSource(
    id: id,
    digest: digest,
    info: info,
    identity: identity,
    version: bumpVersion ? version + 1 : version,
    platform: platform,
    needsProbe: needsProbe,
    enabled: enabled,
    capabilities: capabilities,
    origin: origin,
    github: github,
    autoUpdate: autoUpdate,
  );

  /// Remote tracking and preferences do not change the playback generation.
  LxStoredSource withRemote({
    Uri? origin,
    LxGitHubSource? github,
    bool? autoUpdate,
  }) => LxStoredSource(
    id: id,
    digest: digest,
    info: info,
    identity: identity,
    version: version,
    enabled: enabled,
    capabilities: capabilities,
    platform: platform,
    needsProbe: needsProbe,
    origin: origin ?? this.origin,
    github: github ?? (origin == null ? this.github : null),
    autoUpdate: autoUpdate ?? this.autoUpdate,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'digest': digest,
    'version': version,
    'enabled': enabled,
    if (origin != null) 'origin': origin.toString(),
    if (github != null) 'github': github!.toJson(),
    'autoUpdate': autoUpdate,
    if (platform != null) 'platform': platform!.name,
    if (needsProbe)
      'qualities': qualities.map((quality) => quality.lxValue).toList()
    else
      'platforms': capabilities.toJson(),
  };
}

/// The manifest holds source settings; each entry references an immutable blob
/// verified against its digest before the worker receives any script bytes.
final class LxSourceStore {
  LxSourceStore(this.directory);
  final Future<Directory> Function() directory;

  late final urls = LxUrlCache(
    read: () async {
      final file = _member(await directory(), 'playback-urls.json');
      if (!await file.exists()) return null;
      return utf8.decode(await _boundedRead(file, 1024 * 1024));
    },
    write: (data) async => _replace(
      _member(await directory(), 'playback-urls.json'),
      utf8.encode(data),
    ),
  );

  File _member(Directory root, String name) =>
      File('${root.path}${Platform.pathSeparator}$name');

  Future<List<LxStoredSource>> load() async {
    final root = await directory();
    final manifest = _member(root, 'sources.json');
    if (!await manifest.exists()) return const [];
    final value = jsonDecode(
      utf8.decode(await _boundedRead(manifest, 64 * 1024)),
    );
    if (value is! Map || !const {1, 2, 3}.contains(value['schema'])) {
      throw const FormatException('LX catalog');
    }
    final entries = value['sources'];
    if (entries is! List || entries.length > lxSourceCountLimit) {
      throw const FormatException('LX catalog count');
    }
    final sources = <LxStoredSource>[];
    final seen = <String>{};
    for (final entry in entries) {
      if (entry is! Map ||
          entry['id'] is! String ||
          !_idPattern.hasMatch(entry['id'] as String) ||
          entry['digest'] is! String ||
          !_digestPattern.hasMatch(entry['digest'] as String) ||
          entry['version'] is! int ||
          (entry['version'] as int) < 1 ||
          !seen.add(entry['id'] as String)) {
        continue;
      }
      try {
        final digest = entry['digest'] as String;
        final script = await _readDocument(root, digest);
        // Legacy domain lists are intentionally ignored. Network destinations
        // are checked by the host on demand; no user-maintained list is needed.
        final platforms = entry['platforms'];
        final legacy = value['schema'] != 3 || platforms == null;
        final capabilities = LxMusicCapabilities.fromStorage(
          legacy ? {'tx': entry['qualities'] as List} : platforms as Map,
        );
        final rawPin = entry['platform'];
        final pin = LxPlatform.values
            .where((p) => p.name == rawPin)
            .firstOrNull;
        if (rawPin != null && pin == null) continue;
        sources.add(
          LxStoredSource(
            id: entry['id'] as String,
            digest: digest,
            info: script.info,
            identity: script.identity,
            version: entry['version'] as int,
            enabled:
                entry['enabled'] == true && capabilities.qualities.isNotEmpty,
            platform: pin,
            needsProbe: legacy,
            capabilities: capabilities,
            origin: entry['origin'] == null
                ? null
                : parseLxSourceUri(entry['origin'] as String),
            github: entry['github'] == null
                ? null
                : LxGitHubSource.fromJson(entry['github']),
            autoUpdate: entry['autoUpdate'] != false,
          ),
        );
      } catch (_) {
        // A lost or modified script cannot inherit the enabled source entry.
      }
    }
    return List.unmodifiable(sources);
  }

  Future<LxScriptDocument> read(LxStoredSource source) async =>
      _readDocument(await directory(), source.digest);

  Future<LxScriptDocument> _readDocument(Directory root, String digest) async {
    if (!_digestPattern.hasMatch(digest)) {
      throw const FormatException('LX digest');
    }
    final document = await LxScriptDocument.verify(
      await _boundedRead(_member(root, '$digest.js'), lxScriptLimit),
    );
    if (document.digest != digest) {
      throw const FormatException('Changed LX script');
    }
    return document;
  }

  Future<void> import(LxScriptDocument document) async {
    final root = await directory();
    await root.create(recursive: true);
    await _replace(_member(root, '${document.digest}.js'), document.bytes);
  }

  Future<void> save(List<LxStoredSource> sources) async {
    final root = await directory();
    await root.create(recursive: true);
    await _replace(
      _member(root, 'sources.json'),
      utf8.encode(
        jsonEncode({
          'schema': 3,
          'sources': sources.map((source) => source.toJson()).toList(),
        }),
      ),
    );
  }

  Future<void> discardBlob(String digest) async {
    if (!_digestPattern.hasMatch(digest)) return;
    final file = _member(await directory(), '$digest.js');
    if (await file.exists()) await file.delete();
  }

  Future<void> _replace(File target, List<int> bytes) async {
    final temporary = File(
      '${target.path}.${Random.secure().nextInt(0x7fffffff)}.tmp',
    );
    try {
      await temporary.writeAsBytes(bytes, flush: true);
      await temporary.rename(target.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }
}

Future<Uint8List> _boundedRead(File file, int maximum) async {
  final input = await file.open();
  try {
    // Do not reserve the entire script allowance to read a typical small file.
    final length = await input.length();
    if (length <= 0 || length > maximum) {
      throw const FormatException('LX file size');
    }
    final bytes = Uint8List(length);
    var offset = 0;
    while (offset < length) {
      final n = await input.readInto(bytes, offset);
      if (n == 0) throw const FormatException('Truncated LX file');
      offset += n;
    }
    if (await input.readByte() != -1) {
      throw const FormatException('Changed LX file size');
    }
    return bytes;
  } finally {
    await input.close();
  }
}
