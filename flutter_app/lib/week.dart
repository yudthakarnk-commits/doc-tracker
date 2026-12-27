import 'package:flutter/foundation.dart';

import 'models/doc_record.dart';

/// A week of a specific ISO week-numbering year.
///
/// Week 52 of 2025 and week 52 of 2026 are different weeks, so a bare week
/// number is never enough to identify one.
@immutable
class WeekKey {
  /// ISO week-numbering year. Differs from the calendar year for a few days
  /// each New Year: 2025-12-29 belongs to 2026, 2027-01-01 to 2026.
  final int year;
  final int week;

  const WeekKey(this.year, this.week);

  /// Both fields come from the same Thursday, so they can never disagree.
  factory WeekKey.of(DateTime date) {
    final d = DateTime.utc(date.year, date.month, date.day);
    final dayNr = (d.weekday + 6) % 7; // Mon = 0
    final thursday =
        d.subtract(Duration(days: dayNr)).add(const Duration(days: 3));
    final firstThursdayRef = DateTime.utc(thursday.year, 1, 4);
    final firstDayNr = (firstThursdayRef.weekday + 6) % 7;
    final firstThursday = firstThursdayRef
        .subtract(Duration(days: firstDayNr))
        .add(const Duration(days: 3));
    return WeekKey(thursday.year,
        1 + (thursday.difference(firstThursday).inDays / 7).round());
  }

  static final _ymd = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  /// Null unless [recordDate] is a `yyyy-MM-dd` date.
  static WeekKey? parse(String recordDate) {
    if (!_ymd.hasMatch(recordDate)) return null;
    final date = DateTime.tryParse(recordDate);
    return date == null ? null : WeekKey.of(date);
  }

  String get label => 'Week $week / $year';

  @override
  bool operator ==(Object other) =>
      other is WeekKey && other.year == year && other.week == week;

  @override
  int get hashCode => Object.hash(year, week);

  @override
  String toString() => '$year-$week';
}

/// ISO-8601 week number (matches getISOWeek() in the web app).
///
/// Only for the `week_no` column, which stays an int. Anything that compares
/// or groups weeks uses [WeekKey], so the two can never disagree.
int isoWeek(DateTime date) => WeekKey.of(date).week;

/// Distinct weeks sorted by most recent record date.
List<WeekKey> weeksByRecency(Iterable<DocRecord> records) {
  final latest = <WeekKey, String>{};
  for (final r in records) {
    final key = r.weekKey;
    if (key == null) continue;
    if ((latest[key] ?? '').compareTo(r.recordDate) < 0) {
      latest[key] = r.recordDate;
    }
  }
  final weeks = latest.keys.toList()
    ..sort((a, b) => (latest[b] ?? '').compareTo(latest[a] ?? ''));
  return weeks;
}
