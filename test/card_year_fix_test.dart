import 'package:flutter_test/flutter_test.dart';
import 'package:pos_app/main.dart';

PcReceipt rec(int i, String date) {
  final r = PcReceipt()
    ..page = 1
    ..gridRow = 0
    ..gridCol = i
    ..card = '123456******${7000 + i}'
    ..amount = 100.0 + i
    ..receiptNo = '${100001 + i}'
    ..date = date
    ..time = '10:${10 + i}';
  return r;
}

void main() {
  final now = DateTime(2027, 1, 1);

  group('impossible card year', () {
    test('far years and impossible calendar dates are absurd', () {
      expect(pcYearAbsurd('2099-12-27', now: now), isTrue);
      expect(pcYearAbsurd('2006-12-27', now: now), isTrue);
      expect(pcYearAbsurd('2026-02-31', now: now), isTrue);
      expect(pcYearAbsurd('مش معروف', now: now), isTrue);
      expect(pcYearAbsurd('2026-12-27', now: now), isFalse);
      expect(pcYearAbsurd('2025-12-27', now: now), isFalse);
      expect(pcYearAbsurd('2028-01-01', now: now), isFalse);
      expect(pcYearAbsurd('', now: now), isFalse);
    });

    test('plausible majority ignores absurd years', () {
      expect(
        pcPlausibleMajorityDate([
          '2099-12-27',
          '2099-12-27',
          '2099-12-27',
          '2026-12-27',
        ], now: now),
        '2026-12-27',
      );
      expect(pcPlausibleMajorityDate(['2099-12-27'], now: now), '');
    });

    test('sanitize takes majority, near different stays', () {
      final fileDates = [
        '2026-12-27',
        '2026-12-27',
        '2026-12-27',
        '2099-12-27',
        '2025-12-27',
      ];
      expect(
        pcSanitizeCardDate('2099-12-27', fileDates, now: now),
        '2026-12-27',
      );
      expect(
        pcSanitizeCardDate('2025-12-27', fileDates, now: now),
        '2025-12-27',
      );
      expect(pcSanitizeCardDate('2099-12-27', ['2099-12-27'], now: now), '');
    });
  });

  group('pcJudge date handling', () {
    test('absurd year takes file majority with a note', () {
      final list = [
        rec(0, '2026-12-27'),
        rec(1, '2026-12-27'),
        rec(2, '2026-12-27'),
        rec(3, '2099-12-27'),
        rec(4, '2026-12-27'),
      ];
      pcJudge(list);
      final fixed = list.firstWhere((r) => r.receiptNo == '100004');
      expect(fixed.date, '2026-12-27');
      expect(fixed.notes.any((n) => n.contains('السنة اتقرت غلط')), isTrue);
      expect(fixed.seqNote, isFalse);
    });

    test('near different date stays and is flagged for review', () {
      final list = [
        rec(0, '2026-12-27'),
        rec(1, '2026-12-27'),
        rec(2, '2026-12-27'),
        rec(3, '2025-12-27'),
        rec(4, '2026-12-27'),
      ];
      pcJudge(list);
      final near = list.firstWhere((r) => r.receiptNo == '100004');
      expect(near.date, '2025-12-27');
      expect(near.seqNote, isTrue);
      expect(near.notes.any((n) => n.contains('التاريخ مختلف')), isTrue);
    });

    test('absurd year with no plausible majority is not kept', () {
      final list = [rec(0, '2099-12-27')];
      pcJudge(list);
      expect(list.single.date, '');
      expect(list.single.missing, isTrue);
      expect(
        list.single.notes.any((n) => n.contains('السنة اتقرت غلط')),
        isTrue,
      );
    });
  });

  group('existing stats entries one-time fix', () {
    Map<String, dynamic> entry(String date, String hash, {String x = ''}) => {
      'date': date,
      'unit': 'وحدة',
      'device': 'جهاز',
      'card': '123456******7890',
      'amount': 10,
      'receipt': '1',
      'time': '10:00',
      'sourceHash': hash,
      'app': 'POS2',
      if (x.isNotEmpty) 'extraField': x,
    };

    test('far year in a file group takes group majority, rest untouched', () {
      final entries = [
        entry('2026-12-27', 'h1'),
        entry('2026-12-27', 'h1'),
        entry('2099-12-27', 'h1', x: 'keep-me'),
        entry('2025-12-27', 'h1'),
      ];
      final fixed = csFixFarYearDates(entries, now: now);
      expect(fixed, 1);
      expect(entries[2]['date'], '2026-12-27');
      expect(entries[2]['extraField'], 'keep-me');
      // القريب المختلف ما بيتصلحش
      expect(entries[3]['date'], '2025-12-27');
    });

    test('absurd singleton keeps month and day with a plausible year', () {
      final entries = [
        entry('2026-12-27', 'h1'),
        entry('2026-12-27', 'h1'),
        entry('2099-12-20', ''),
      ];
      final fixed = csFixFarYearDates(entries, now: now);
      expect(fixed, 1);
      expect(entries[2]['date'], '2026-12-20');
    });

    test('clean entries are not touched', () {
      final entries = [
        entry('2026-12-27', 'h1'),
        entry('2026-12-28', 'h2'),
        entry('', 'h3'),
      ];
      expect(csFixFarYearDates(entries, now: now), 0);
      expect(entries[0]['date'], '2026-12-27');
      expect(entries[1]['date'], '2026-12-28');
    });

    test('all-absurd group falls back instead of keeping far year', () {
      final entries = [entry('2099-12-27', 'h9'), entry('2099-12-27', 'h9')];
      final fixed = csFixFarYearDates(entries, now: now);
      expect(fixed, 2);
      expect(entries[0]['date'], '2026-12-27');
      expect(entries[1]['date'], '2026-12-27');
    });
  });
}
