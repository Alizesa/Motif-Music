import 'lx_source_store.dart';
import 'lx_github_release.dart';

/// Never use a shortened display name or an internal installation ID to match.
bool matchesLxSource(
  LxStoredSource source,
  LxScriptDocument document, {
  Uri? origin,
}) {
  final old = source.identity;
  final next = document.identity;
  final oldId = old['id'] ?? '';
  final newId = next['id'] ?? '';
  if (oldId.isNotEmpty && newId.isNotEmpty) return oldId == newId;
  if (origin != null && source.origin == origin) return true;
  final release = source.releaseSource;
  final incoming = LxGitHubSource.fromUri(origin);
  if (release != null &&
      incoming != null &&
      release.sameAssetFamily(incoming)) {
    return true;
  }
  final name = next['name'] ?? '';
  if (name.isEmpty || name == '自定义音源' || name != old['name']) return false;
  // A unique full name is useful for older LX headers without an explicit ID.
  // Conflicting authors or homepages distinguish different scripts.
  for (final key in ['author', 'homepage']) {
    final a = old[key] ?? '';
    final b = next[key] ?? '';
    if (a.isNotEmpty && b.isNotEmpty && a != b) return false;
  }
  return true;
}
