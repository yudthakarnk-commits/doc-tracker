import 'models/doc_record.dart';

/// Distinct week numbers sorted by most recent record date.
List<int> weeksByRecency(Iterable<DocRecord> records) {
  final latest = <int, String>{};
  for (final r in records) {
    if (r.recordDate.isEmpty) continue;
    if ((latest[r.weekNo] ?? '').compareTo(r.recordDate) < 0) {
      latest[r.weekNo] = r.recordDate;
    }
  }
  final weeks = latest.keys.toList()
    ..sort((a, b) => (latest[b] ?? '').compareTo(latest[a] ?? ''));
  return weeks;
}
