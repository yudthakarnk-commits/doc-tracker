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
}
