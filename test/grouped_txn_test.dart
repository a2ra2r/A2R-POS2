import 'package:flutter_test/flutter_test.dart';
import 'package:pos_app/main.dart';

void main() {
  setUp(() {
    groupedTxnByNum = <int, int>{};
    batchTxnByNum = <int, int>{4: 60};
    sysTxnByNum = <int, int>{4: 67};
    batchAmtByNum = <int, double>{4: 1000};
    sysAmtByNum = <int, double>{4: 1000};
  });

  test('amount match makes system-batch difference grouped', () {
    expect(groupedTxnFor(4), 7);
  });

  test('amount mismatch does not hide missing receipts as grouped', () {
    sysAmtByNum[4] = 1100;
    expect(groupedTxnFor(4), 0);
  });

  test('manual grouped value wins', () {
    groupedTxnByNum[4] = 5;
    expect(groupedTxnFor(4), 5);
  });
}
