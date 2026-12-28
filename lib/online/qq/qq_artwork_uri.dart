// QQ can advertise both covers and avatars with http or no scheme. Only
// return HTTPS URLs to image providers, without embedded credentials.
Uri? qqArtworkUri(Object? raw) {
  if (raw is! String || raw.length > 2048) return null;
  final text = raw.trim();
  final uri = Uri.tryParse(text.startsWith('//') ? 'https:$text' : text);
  if (uri == null ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    return null;
  }
  if (uri.scheme == 'https') return uri;
  if (!text.toLowerCase().startsWith('http://')) return null;
  final https = uri.replace(scheme: 'https');
  return https.toString().length <= 2048 ? https : null;
}
