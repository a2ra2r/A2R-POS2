import 'package:flutter_test/flutter_test.dart';
import 'package:pos_app/main.dart';

CardStatEntry e(
  String date,
  String unit,
  String device,
  String card,
  double amount, {
  String receipt = '1',
  String time = '10:00',
}) => CardStatEntry(
  date: date,
  unit: unit,
  device: device,
  card: card,
  amount: amount,
  receipt: receipt,
  time: time,
  sourceHash: 'h',
  app: 'POS2',
);

void main() {
  final entries = [
    e('2027-01-01', 'أبيس', 'أبيس 1', '123456******7890', 100),
    e('2027-01-01', 'أبيس', 'أبيس 2', '123456******7890', 50, receipt: '2'),
    e('2026-12-31', 'أبيس', 'أبيس 1', '654321******0987', 70),
    e('2027-01-01', 'برج العرب', 'برج العرب 1', '111111******2222', 30),
  ];

  test('day mode filters by day, unit and device when chosen', () {
    expect(csExportFilter(entries, mode: 0, day: '2027-01-01').length, 3);
    expect(
      csExportFilter(
        entries,
        mode: 0,
        day: '2027-01-01',
        unit: 'أبيس',
        device: 'أبيس 2',
      ).length,
      1,
    );
    expect(csExportFilter(entries, mode: 0).length, 4);
  });

  test('whole unit mode takes all its devices and ignores device', () {
    final picked = csExportFilter(
      entries,
      mode: 1,
      unit: 'أبيس',
      device: 'أبيس 1',
    );
    expect(picked.length, 3);
    expect(picked.map((x) => x.device).toSet(), {'أبيس 1', 'أبيس 2'});
  });

  test('specific device mode takes that device inside the unit only', () {
    final picked = csExportFilter(
      entries,
      mode: 2,
      unit: 'أبيس',
      device: 'أبيس 1',
    );
    expect(picked.length, 2);
    expect(
      csExportFilter(
        entries,
        mode: 2,
        day: '2027-01-01',
        unit: 'أبيس',
        device: 'أبيس 1',
      ).length,
      1,
    );
  });

  test('export sheets carry all data masked with totals formulas', () {
    final sheets = csExportSheets(entries, desc: 'اختبار');
    expect(sheets.keys, [
      'كل البيانات',
      'ملخص الكروت',
      'المكررة بس',
      'مصنفة بالوحدة والجهاز',
      'الملخص',
    ]);
    // عنوان + 4 سجلات + إجمالي، والكارت مقنّع زي المطبوع
    expect(sheets['كل البيانات']!.length, 6);
    expect(sheets['كل البيانات']![1][3].v, '123456******7890');
    expect(sheets['كل البيانات']!.last[4].formula, 'SUM(E2:E5)');
    // ملخص الكروت فيه اللي ظهر مرة واحدة كمان: 3 كروت + عنوان + إجمالي
    expect(sheets['ملخص الكروت']!.length, 5);
    // المكررة بس: كارت واحد مكرر + عنوان + إجمالي
    expect(sheets['المكررة بس']!.length, 3);
  });

  test('export file name carries the selection', () {
    expect(
      csExportFileName(mode: 0, day: '2027-01-01'),
      'استخراج بيانات الكروت - 2027-01-01.xlsx',
    );
    expect(
      csExportFileName(mode: 1, unit: 'أبيس', device: 'أبيس 1'),
      'استخراج بيانات الكروت - أبيس.xlsx',
    );
    expect(
      csExportFileName(mode: 2, unit: 'أبيس', device: 'أبيس 1'),
      'استخراج بيانات الكروت - أبيس - أبيس 1.xlsx',
    );
    expect(
      csExportFileName(mode: 0),
      'استخراج بيانات الكروت - كل البيانات.xlsx',
    );
  });
}
