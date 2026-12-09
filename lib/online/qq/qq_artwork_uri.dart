import 'auth/qq_credential.dart' show qqAvatar;

// QQ catalog responses still advertise some CDN covers as http. Upgrade the URI,
// never the transport policy, and apply the same checks as other QQ images.
Uri? qqArtworkUri(Object? raw) {
  if (raw is! String || raw.length > 2048) return null;
  final text = raw.trim();
  if (!text.toLowerCase().startsWith('http://')) return qqAvatar(text);
  final http = Uri.tryParse(text);
  return http == null
      ? null
      : qqAvatar(http.replace(scheme: 'https').toString());
}
