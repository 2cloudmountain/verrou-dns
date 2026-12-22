const _months = {
  'Jan': 1,
  'Feb': 2,
  'Mar': 3,
  'Apr': 4,
  'May': 5,
  'Jun': 6,
  'Jul': 7,
  'Aug': 8,
  'Sep': 9,
  'Oct': 10,
  'Nov': 11,
  'Dec': 12,
};

final _imfFixdate = RegExp(
  r'^(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun), (\d{2}) '
  r'(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) (\d{4}) '
  r'(\d{2}):(\d{2}):(\d{2}) GMT$',
);

/// Parses an HTTP `Date` header in IMF-fixdate format (RFC 9110), e.g.
/// `Tue, 01 Dec 2026 12:00:00 GMT`. Returns `null` for anything else: the
/// obsolete formats are not sent by the servers we talk to.
DateTime? parseHttpDate(String value) {
  final match = _imfFixdate.firstMatch(value.trim());
  if (match == null) return null;
  final day = int.parse(match.group(1)!);
  final month = _months[match.group(2)]!;
  final year = int.parse(match.group(3)!);
  final hour = int.parse(match.group(4)!);
  final minute = int.parse(match.group(5)!);
  final second = int.parse(match.group(6)!);
  final date = DateTime.utc(year, month, day, hour, minute, second);
  // Reject impossible values that DateTime would silently roll over.
  if (date.day != day || hour > 23 || minute > 59 || second > 59) return null;
  return date;
}
