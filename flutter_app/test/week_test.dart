import 'package:flutter_test/flutter_test.dart';

import 'package:doc_tracker/models/doc_record.dart';
import 'package:doc_tracker/week.dart';

DocRecord rec(String date, int week, {int actual = 0}) => DocRecord(
      weekNo: week,
      recordDate: date,
      hatchery: 'Kluang',
      customerType: 'Customer',
      customerName: 'Test',
      totalActual: actual,
    );

void main() {
  group('week list', () {
    test('week 52 of 2025 and week 52 of 2026 are two different weeks', () {
      // Both deliveries fall in a week numbered 52, a year apart. The picker
      // shows one entry per week, so it has to offer two of them. Production
      // holds 10 such records in 2025 and 33 in 2026.
      final weeks = weeksByRecency([
        rec('2025-12-23', 52, actual: 121900),
        rec('2026-12-23', 52, actual: 749900),
      ]);

      expect(weeks.length, 2);
    });

    test('one week of one year stays a single entry', () {
      final weeks = weeksByRecency([
        rec('2026-12-21', 52),
        rec('2026-12-23', 52),
        rec('2026-12-25', 52),
      ]);

      expect(weeks.length, 1);
    });

    test('weeks come back most recent first', () {
      final weeks = weeksByRecency([
        rec('2026-12-07', 50),
        rec('2026-12-23', 52),
        rec('2026-12-14', 51),
      ]);

      expect(weeks.length, 3);
      expect(weeks.first, weeksByRecency([rec('2026-12-23', 52)]).single);
      expect(weeks.last, weeksByRecency([rec('2026-12-07', 50)]).single);
    });

    test('records with no date are left out', () {
      expect(weeksByRecency([rec('', 52)]), isEmpty);
    });
  });

  group('WeekKey.of', () {
    test('agrees with Postgres across the year boundary', () {
      // date_part('week', ...) in Postgres is the ISO week, and its year is the
      // ISO week-numbering year, which is what WeekKey has to reproduce.
      const expected = {
        '2025-12-22': WeekKey(2025, 52),
        '2025-12-29': WeekKey(2026, 1),
        '2026-01-01': WeekKey(2026, 1),
        '2026-11-08': WeekKey(2026, 45), // Sunday, so the week before it
        '2026-11-09': WeekKey(2026, 46),
        '2026-12-21': WeekKey(2026, 52),
        '2026-12-28': WeekKey(2026, 53), // 2026 has 53 ISO weeks
      };

      expected.forEach((date, want) {
        expect(WeekKey.of(DateTime.parse(date)), want, reason: date);
      });
    });

    test('isoWeek reports the same week number', () {
      expect(isoWeek(DateTime.parse('2026-12-28')), 53);
      expect(isoWeek(DateTime.parse('2025-12-29')), 1);
    });
  });

  group('WeekKey.parse', () {
    test('reads a yyyy-MM-dd record date', () {
      expect(WeekKey.parse('2026-12-28'), const WeekKey(2026, 53));
    });

    test('is null on anything else', () {
      for (final junk in [
        '',
        'none',
        '2026',
        '2026-12',
        '2026/12/28',
        '28-12-2026',
        '2026-12-28T09:30:00', // a timestamp is not a record_date
      ]) {
        expect(WeekKey.parse(junk), isNull, reason: junk);
      }
    });
  });

  group('WeekKey equality', () {
    test('equal keys are interchangeable as keys and in contains', () {
      const week52of2026 = WeekKey(2026, 52);
      final fromDate = WeekKey.of(DateTime.parse('2026-12-21'));

      expect(fromDate, week52of2026);
      expect(fromDate.hashCode, week52of2026.hashCode);
      expect({week52of2026: 'picked'}[fromDate], 'picked');
      expect([week52of2026].contains(fromDate), isTrue);
    });

    test('the same week number in another year is a different key', () {
      expect(const WeekKey(2025, 52), isNot(const WeekKey(2026, 52)));
      expect({const WeekKey(2025, 52): 'a'}[const WeekKey(2026, 52)], isNull);
    });

    test('label names the year', () {
      expect(const WeekKey(2026, 52).label, 'Week 52 / 2026');
    });
  });
}
