import 'dart:convert';

import '../qq_artwork_uri.dart';
import '../qq_response_parser.dart' show qqText;
import 'qq_auth_error.dart';

String? normalizeQqAccountId(Object? value) {
  if (value is! String && value is! int) return null;
  final text = value
      .toString()
      .trim()
      .replaceFirst(RegExp(r'^o'), '')
      .replaceFirst(RegExp(r'^0+'), '');
  return RegExp(r'^\d{1,20}$').hasMatch(text) ? text : null;
}

Map<String, String> qqCookieValues(String value) {
  if (value.length > 32768 || RegExp(r'[\r\n\x00]').hasMatch(value)) {
    throw const QqAuthException(QqAuthErrorKind.malformed);
  }
  final result = <String, String>{};
  for (final part in value.split(';')) {
    final separator = part.indexOf('=');
    if (separator <= 0) continue;
    final name = part.substring(0, separator).trim();
    final text = part.substring(separator + 1).trim();
    if (!RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(name) ||
        text.length > 8192 ||
        RegExp(r'[\x00-\x20\x7f]').hasMatch(text)) {
      continue;
    }
    result[name] = text;
  }
  return result;
}

String qqCookieHeader(Map<String, String> values) =>
    values.entries.map((entry) => '${entry.key}=${entry.value}').join('; ');

String mergeQqCookies(String first, String second) =>
    qqCookieHeader({...qqCookieValues(first), ...qqCookieValues(second)});

String? _dataAccountId(Map<String, Object?> data) => const [
  'musicid',
  'str_musicid',
  'musicId',
  'userid',
  'user_id',
  'uin',
].map((key) => normalizeQqAccountId(data[key])).whereType<String>().firstOrNull;

// Login and web profile responses wrap the same fields differently. Prefer a
// specific head picture over a generic logo, even when it is nested deeper.
const _avatarFields = [
  'headpic',
  'headpicurl',
  'headurl',
  'avatar',
  'avatarurl',
  'head',
  'portrait',
  'face',
  'photo',
  'logo',
];

const _nicknameFields = [
  'nick',
  'nickname',
  'strnickname',
  'strnick',
  'displayname',
  'username',
  'hostname',
  'name',
];

final _fallbackName = RegExp(r'^QQ\s*(?:用户|音乐账号)$');

String? _nickname(String? raw) {
  final name = raw?.trim();
  if (name == null ||
      name.isEmpty ||
      name == 'null' ||
      _fallbackName.hasMatch(name)) {
    return null;
  }
  return name.length > 512 ? String.fromCharCodes(name.runes.take(512)) : name;
}

typedef QqProfile = ({String? nickname, Uri? avatar});

QqProfile qqProfile(Object? data, String accountId, {bool nested = true}) {
  Uri? avatar;
  String? nickname;
  var avatarPriority = _avatarFields.length;
  var namePriority = _nicknameFields.length;
  void visit(Object? value, int depth) {
    if (depth > 6 || (avatarPriority == 0 && namePriority == 0)) return;
    if (value is List) {
      for (final item in value) {
        visit(item, depth + 1);
      }
    } else if (value is Map<String, Object?>) {
      final owner = _dataAccountId(value);
      if (owner != null && owner != accountId) return;
      for (final entry in value.entries) {
        if (entry.value is! String) continue;
        final field = entry.key
            .toLowerCase()
            .replaceAll('_', '')
            .replaceAll('-', '');
        final image = _avatarFields.indexOf(field);
        if (image >= 0 && image < avatarPriority) {
          if (qqArtworkUri(entry.value) case final uri?) {
            avatar = uri;
            avatarPriority = image;
          }
        }
        final name = _nicknameFields.indexOf(field);
        if (name >= 0 && name < namePriority) {
          if (_nickname(qqText(entry.value)) case final text?) {
            nickname = text;
            namePriority = name;
          }
        }
      }
      if (nested) {
        for (final child in value.values) {
          visit(child, depth + 1);
        }
      }
    }
  }

  visit(data, 0);
  return (nickname: nickname, avatar: avatar);
}

const _avatarCookies = {'avatar', 'avatarUrl', 'headpic'};
const _nicknameCookies = {'nickname', 'nick', 'nickName'};

String? _cookieNickname(Map<String, String> values) {
  for (final key in _nicknameCookies) {
    final raw = values[key];
    if (raw == null) continue;
    try {
      if (_nickname(qqText(Uri.decodeComponent(raw))) case final name?) {
        return name;
      }
    } on ArgumentError {
      continue;
    } on FormatException {
      continue;
    }
  }
  return null;
}

Uri? _cookieAvatar(Map<String, String> values) {
  for (final key in _avatarCookies) {
    final raw = values[key];
    if (raw == null) continue;
    if (qqArtworkUri(raw) case final uri?) return uri;
    try {
      if (qqArtworkUri(Uri.decodeComponent(raw)) case final uri?) return uri;
    } on ArgumentError {
      // Invalid percent escapes.
      continue;
    } on FormatException {
      // Invalid UTF-8.
      continue;
    }
  }
  return null;
}

class QqAccount {
  const QqAccount({required this.id, required this.name, this.avatar});
  static const fallbackName = 'QQ 用户';
  final String id;
  final String name;
  final Uri? avatar;
  String? get nickname => _nickname(name);

  Uri? get fallbackAvatar {
    final uin = normalizeQqAccountId(id);
    return uin == null
        ? null
        : Uri.https('q1.qlogo.cn', '/g', {'b': 'qq', 'nk': uin, 's': '640'});
  }
}

class QqCredential {
  QqCredential({required this.account, required this.cookie}) {
    final values = qqCookieValues(cookie);
    if (account.id != accountIdFromCookies(values) ||
        musicKeyFromCookies(values).isEmpty) {
      throw const QqAuthException(QqAuthErrorKind.malformed);
    }
  }

  final QqAccount account;
  final String cookie;
  Map<String, String> get values => qqCookieValues(cookie);
  String get accountId => account.id;
  String get musicKey => musicKeyFromCookies(values);
  int get loginType =>
      int.tryParse(values['loginType'] ?? '') ??
      (musicKey.startsWith('W_X') ? 1 : 2);

  DateTime? get expiresAt {
    final expiry = int.tryParse(values['expired_at'] ?? '');
    if (expiry != null && expiry > 1000000000 && expiry < 100000000000) {
      return DateTime.fromMillisecondsSinceEpoch(expiry * 1000, isUtc: true);
    }
    final created = int.tryParse(values['musickeyCreateTime'] ?? '');
    final lifetime = int.tryParse(values['keyExpiresIn'] ?? '');
    if (created != null &&
        created > 1000000000 &&
        lifetime != null &&
        lifetime > 0 &&
        lifetime < 315360000) {
      return DateTime.fromMillisecondsSinceEpoch(
        (created + lifetime) * 1000,
        isUtc: true,
      );
    }
    return null;
  }

  Map<String, Object?> toSecretJson() => {
    'id': account.id,
    'name': account.name,
    'avatar': account.avatar?.toString(),
    'cookie': cookie,
  };

  factory QqCredential.fromSecretJson(Object? value) {
    if (value is! Map<String, Object?> ||
        value['id'] is! String ||
        value['name'] is! String ||
        value['cookie'] is! String) {
      throw const QqAuthException(QqAuthErrorKind.malformed);
    }
    final cookie = value['cookie']! as String;
    final cookies = qqCookieValues(cookie);
    return QqCredential(
      account: QqAccount(
        id: value['id']! as String,
        name:
            _nickname(value['name']! as String) ??
            _cookieNickname(cookies) ??
            QqAccount.fallbackName,
        avatar: qqArtworkUri(value['avatar']) ?? _cookieAvatar(cookies),
      ),
      cookie: cookie,
    );
  }

  factory QqCredential.fromLoginData(
    Map<String, Object?> data, {
    String cookie = '',
    int? loginType,
    QqAccount? previousAccount,
  }) {
    final id = _dataAccountId(data);
    final key =
        ['musickey', 'music_key', 'qqmusic_key', 'qm_keyst', 'strMusicKey']
            .map((key) => data[key])
            .whereType<String>()
            .where((value) => value.isNotEmpty)
            .firstOrNull;
    if (id == null || key == null) {
      throw const QqAuthException(QqAuthErrorKind.malformed);
    }
    const allowed = [
      'openid',
      'refresh_token',
      'access_token',
      'expired_at',
      'musicid',
      'str_musicid',
      'musickey',
      'unionid',
      'refresh_key',
      'musickeyCreateTime',
      'keyExpiresIn',
      'first_login',
      'bindAccountType',
      'needRefreshKeyIn',
      'encryptUin',
      'encrypt_uin',
      'loginType',
    ];
    if (RegExp(r'[;\x00-\x20\x7f]').hasMatch(key)) {
      throw const QqAuthException(QqAuthErrorKind.malformed);
    }
    final cookies = qqCookieValues(cookie);
    final cookieOwner = accountIdFromCookies(cookies);
    if (cookieOwner != null && cookieOwner != id) {
      cookies.removeWhere(
        (key, _) =>
            _avatarCookies.contains(key) || _nicknameCookies.contains(key),
      );
    }
    final values = <String, String>{
      ...cookies,
      for (final name in allowed)
        if (data[name] != null && data[name].toString().isNotEmpty)
          name: data[name].toString(),
      'musicid': id,
      'musickey': key,
      'uin': 'o${id.padLeft(10, '0')}',
      'qqmusic_uin': id,
      'qqmusic_key': key,
      'qm_keyst': key,
      'authst': key,
      if (loginType != null) 'loginType': '$loginType',
    };
    // Renewal can omit profile fields. Only reuse them for the same account.
    final previous = previousAccount?.id == id ? previousAccount : null;
    final profile = qqProfile(data, id);
    return QqCredential(
      account: QqAccount(
        id: id,
        name:
            profile.nickname ??
            _cookieNickname(cookies) ??
            previous?.nickname ??
            QqAccount.fallbackName,
        avatar: profile.avatar ?? _cookieAvatar(cookies) ?? previous?.avatar,
      ),
      cookie: qqCookieHeader(values),
    );
  }

  @override
  String toString() => 'QqCredential(redacted)';
}

String? accountIdFromCookies(Map<String, String> values) =>
    [
          'str_musicid',
          'musicid',
          'qqmusic_uin',
          'userid',
          'user_id',
          'uin',
          'wxuin',
          'ptui_loginuin',
          'luin',
          'pt2gguin',
          'superuin',
          'p_uin',
        ]
        .map((field) => normalizeQqAccountId(values[field]))
        .whereType<String>()
        .firstOrNull;

String musicKeyFromCookies(Map<String, String> values) =>
    ['musickey', 'qqmusic_key', 'qm_keyst', 'authst']
        .map((field) => values[field])
        .whereType<String>()
        .where((value) => value.isNotEmpty)
        .firstOrNull ??
    '';

abstract interface class QqCredentialVault {
  Future<String?> read();
  Future<void> write(String value);
}

String encodeQqSession(String deviceId, QqCredential? credential) =>
    jsonEncode({
      'version': 1,
      'deviceId': deviceId,
      'credential': credential?.toSecretJson(),
    });
