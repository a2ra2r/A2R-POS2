import 'package:flutter_test/flutter_test.dart';
import 'package:pos_app/main.dart';

void main() {
  test('new day asks only when yesterday files exist', () {
    final now = DateTime(2026, 12, 30);
    expect(newDayShouldAsk('2026-12-29', now, true), isTrue);
    expect(newDayShouldAsk('2026-12-29', now, false), isFalse);
    expect(newDayShouldAsk('2026-12-30', now, true), isFalse);
  });

  test('clearing happens only after an explicit yes', () {
    expect(newDayShouldClear(true), isTrue);
    expect(newDayShouldClear(false), isFalse);
    expect(newDayShouldClear(null), isFalse);
  });
}
