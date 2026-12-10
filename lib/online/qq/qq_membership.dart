/// Null means unknown, never an inferred non-member. QQ pure dates expire at
/// the *end* of that day in Shanghai, independent of the device time zone.
typedef QqMembership = ({bool vip, DateTime? until});

QqMembership? parseQqMembership(Map<String, Object?> data, DateTime now) {
  final id = data['identity'];
  if (id is! Map) return null;
  var known = false, ambiguous = false;
  DateTime? latest;
  for (final (flag, end) in [
    (id['vip'], id['overdate']),
    (id['HugeVip'], id['HugeVipEnd']),
    (data['svip'], data['send']),
    (id['eight'], id['eightEnd']),
    (id['twelve'], id['twelveEnd']),
    (id['CPLoverFlag'], id['CPLoverEnd']),
  ]) {
    if (flag == null) continue;
    if (flag == 0 || flag == '0') {
      known = true;
      continue;
    }
    if (flag != 1 && flag != '1') {
      ambiguous = true;
      continue;
    }
    final text = end?.toString().trim() ?? '';
    if (text.isEmpty) return (vip: true, until: null);
    final date = _end(text);
    if (date == null) {
      ambiguous = true;
      continue;
    }
    known = true;
    if (date.isAfter(now) && (latest == null || date.isAfter(latest))) {
      latest = date;
    }
  }
  return latest != null
      ? (vip: true, until: latest)
      : known && !ambiguous
      ? (vip: false, until: null)
      : null;
}

DateTime? _end(String text) {
  if (RegExp(r'^\d{10}(?:\d{3})?$').hasMatch(text)) {
    return DateTime.fromMillisecondsSinceEpoch(
      int.parse(text) * (text.length == 10 ? 1000 : 1),
      isUtc: true,
    );
  }
  final m =
      RegExp(r'^(\d{4})-(\d{2})-(\d{2})(?: (\d{2}):(\d{2}):(\d{2}))?$')
          .firstMatch(text) ??
      RegExp(r'^(\d{4})(\d{2})(\d{2})(?:(\d{2})(\d{2})(\d{2}))?$')
          .firstMatch(text);
  if (m == null) return null;
  int n(int i) => int.parse(m[i] ?? '0');
  final d = DateTime.utc(n(1), n(2), n(3), n(4), n(5), n(6));
  if (d.year != n(1) ||
      d.month != n(2) ||
      d.day != n(3) ||
      d.hour != n(4) ||
      d.minute != n(5) ||
      d.second != n(6)) {
    return null;
  }
  return d.add(Duration(hours: m[4] == null ? 16 : -8));
}
