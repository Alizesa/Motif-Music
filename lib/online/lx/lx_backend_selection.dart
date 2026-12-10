/// Provenance is kept outside script options. Only [uri] can be opened:
/// it has already passed the public HTTPS URL policy.
typedef LxEndpoint = ({Uri uri, bool upgraded});

/// One foreground selection, speculative slot or download. Never persisted,
/// shared between tracks, or used to alter TLS/trust policy.
final class LxBackendSelection {
  String? _host, _source;

  bool get recovering => _host != null;
  bool needsIndependentReply(String sourceId) => _source == sourceId;
  bool excludesHost(String host) => _host == host;
  bool allows(LxEndpoint endpoint) =>
      !recovering || (!endpoint.upgraded && !excludesHost(endpoint.uri.host));

  void abandonUpgrade(String sourceId, String host) {
    if (recovering) {
      throw StateError('Already selecting an independent HTTPS backend');
    }
    _source = sourceId;
    _host = host;
  }
}
