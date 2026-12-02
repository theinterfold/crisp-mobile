const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String _two(int n) => n.toString().padLeft(2, '0');

/// A unix time in the phone's time zone: `Dec 2, 16:52`.
String formatLocal(int unixSeconds) {
  final t = DateTime.fromMillisecondsSinceEpoch(unixSeconds * 1000).toLocal();
  return '${_months[t.month - 1]} ${t.day}, ${_two(t.hour)}:${_two(t.minute)}';
}

/// `2 h 14 min`, `12 min` or `under a minute`.
String formatDuration(Duration d) {
  final minutes = d.inMinutes;
  if (minutes < 1) return 'under a minute';
  if (minutes < 60) return '$minutes min';
  final hours = d.inHours;
  if (hours < 48) return '$hours h ${_two(minutes % 60)} min';
  return '${d.inDays} d ${hours % 24} h';
}

/// `0:07`, `1:05`: a stopwatch.
String formatClock(Duration d) => '${d.inMinutes}:${_two(d.inSeconds % 60)}';

/// `4.2 s` for a step of the proof.
String formatSeconds(Duration d) => '${(d.inMilliseconds / 1000).toStringAsFixed(1)} s';

/// `0xa59d…dbd5`.
String shortAddress(String address) =>
    address.length <= 12 ? address : '${address.substring(0, 6)}…${address.substring(address.length - 4)}';

/// What an option is called. CRISP polls list Yes first and No second; a round with more options
/// has no names on the server, so they are numbered.
String optionLabel(int index, int count) => count == 2 ? (index == 0 ? 'Yes' : 'No') : 'Option ${index + 1}';
