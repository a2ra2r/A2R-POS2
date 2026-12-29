import 'package:flutter_test/flutter_test.dart';
import 'package:pos_app/main.dart';

PcReceipt rec(int row, int col, String no) => PcReceipt()
  ..gridRow = row
  ..gridCol = col
  ..receiptNo = no
  ..card = '507803******1234'
  ..amount = 100.0;

void main() {
  test('whole invented row repeating previous row is dropped', () {
    final recs = [
      for (var c = 0; c < 5; c++) rec(0, c, '10000$c'),
      for (var c = 0; c < 5; c++) rec(1, c, '10001$c'),
      for (var c = 0; c < 5; c++) rec(2, c, '10001$c'),
    ];
    expect(pcDropInventedDuplicateRow(recs).length, 10);
  });

  test('single genuine duplicate receipt is kept', () {
    final recs = [
      for (var c = 0; c < 5; c++) rec(0, c, '10000$c'),
      rec(1, 0, '100000'),
      for (var c = 1; c < 5; c++) rec(1, c, '10002$c'),
    ];
    expect(pcDropInventedDuplicateRow(recs).length, 10);
  });
}
