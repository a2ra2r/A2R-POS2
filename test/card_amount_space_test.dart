import 'package:flutter_test/flutter_test.dart';
import 'package:pos_app/main.dart';

PcLine line(String text, double cx, double cy) =>
    PcLine(text, cx, cy, cx - 40, cx + 40, cy - 8, cy + 8);

void main() {
  group('card amount printed with a space instead of decimal point', () {
    test('reads amount line with and without EGP or AMOUNT', () {
      expect(pcCardAmountIn('140 20 EGP'), 140.20);
      expect(pcCardAmountIn('140 20'), 140.20);
      expect(pcCardAmountIn('AMOUNT 140 20'), 140.20);
      expect(pcCardAmountIn('AMOUNT: 140 20 EGP'), 140.20);
    });

    test('reads space thousands and space decimal separator', () {
      expect(pcCardAmountIn('1 234 56 EGP'), 1234.56);
      expect(pcCardAmountIn('12 345 67'), 12345.67);
    });

    test('reads amount split into adjacent OCR lines', () {
      expect(
        pcCardAmountOfLines([line('140', 100, 100), line('20 EGP', 190, 100)]),
        140.20,
      );
      expect(
        pcCardAmountOfLines([line('AMOUNT 140', 100, 100), line('20', 190, 100)]),
        140.20,
      );
      expect(
        pcCardAmountOfLines([line('140 20', 100, 100), line('EGP', 190, 100)]),
        140.20,
      );
    });

    test('keeps normal decimal amounts unchanged', () {
      expect(pcCardAmountIn('140.20 EGP'), 140.20);
      expect(pcCardAmountIn('1,234.56 EGP'), 1234.56);
      expect(pcCardAmountIn('40970EGP'), 409.70);
      expect(pcCardAmountIn('1 4 0 2 0 EGP'), 140.20);
    });

    test('does not turn dates, times, or version lines into amounts', () {
      expect(pcCardAmountIn('DATE 29 12 2026'), isNull);
      expect(pcCardAmountIn('TIME 14 34'), isNull);
      expect(pcCardAmountIn('App Version 1 06'), isNull);
      expect(pcCardAmountIn('TERMINAL 1234 56'), isNull);
    });
  });
}
