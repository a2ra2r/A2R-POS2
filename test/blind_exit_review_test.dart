import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:pos_app/main.dart';

void main() {
  group('Output review pure helpers', () {
    test('computePdfBytesFingerprint changes on 1-byte mutation', () {
      final a = [1, 2, 3, 4, 5, 6, 7, 8];
      final b = [1, 2, 3, 4, 9, 6, 7, 8];
      final fp1 = computePdfBytesFingerprint(Uint8List.fromList(a));
      final fp2 = computePdfBytesFingerprint(Uint8List.fromList(a));
      final fp3 = computePdfBytesFingerprint(Uint8List.fromList(b));
      expect(fp1, equals(fp2));
      expect(fp1, isNot(equals(fp3)));
    });

    test('detectVerticalReceiptSplits keeps single receipt intact', () {
      final im = img.Image(width: 400, height: 600);
      img.fill(im, color: img.ColorRgb8(255, 255, 255));
      img.fillRect(im,
          x1: 40, y1: 40, x2: 360, y2: 560, color: img.ColorRgb8(30, 30, 30));
      final parts = detectVerticalReceiptSplits(im);
      expect(parts.length, equals(1));
      expect(parts.first.x0, equals(0));
      expect(parts.first.x1, equals(400));
    });

    test('detectVerticalReceiptSplits splits 2 side-by-side receipts', () {
      final im = img.Image(width: 600, height: 600);
      img.fill(im, color: img.ColorRgb8(255, 255, 255));
      img.fillRect(im,
          x1: 20, y1: 40, x2: 260, y2: 550, color: img.ColorRgb8(20, 20, 20));
      img.fillRect(im,
          x1: 340, y1: 40, x2: 580, y2: 550, color: img.ColorRgb8(20, 20, 20));
      final parts = detectVerticalReceiptSplits(im);
      expect(parts.length, equals(2));
      expect(parts[0].x1, lessThan(340));
      expect(parts[0].x1, greaterThan(260));
      expect(parts[1].x0, equals(parts[0].x1));
    });

    test('detectVerticalReceiptSplits splits 3 side-by-side receipts', () {
      final im = img.Image(width: 900, height: 600);
      img.fill(im, color: img.ColorRgb8(255, 255, 255));
      img.fillRect(im,
          x1: 15, y1: 40, x2: 260, y2: 550, color: img.ColorRgb8(20, 20, 20));
      img.fillRect(im,
          x1: 325, y1: 40, x2: 575, y2: 550, color: img.ColorRgb8(20, 20, 20));
      img.fillRect(im,
          x1: 640, y1: 40, x2: 885, y2: 550, color: img.ColorRgb8(20, 20, 20));
      final parts = detectVerticalReceiptSplits(im);
      expect(parts.length, equals(3));
    });

    test('voteOutputReviewReads resolves 2-of-3 majority cleanly', () {
      final s = voteOutputReviewReads(
        pageNo: 3,
        sliceNo: 1,
        reads: const [
          OutputReviewCandidate(
              orderNum: 2, amount: 150.0, txn: 4, batchNo: '0012', date: '29.12', pass: 'raw220'),
          OutputReviewCandidate(
              orderNum: 2, amount: 180.0, txn: 4, batchNo: '0012', date: '29.12', pass: 'enh220'),
          OutputReviewCandidate(
              orderNum: 2, amount: 150.0, txn: 4, batchNo: '0012', date: '29.12', pass: 'hc220'),
        ],
      );
      expect(s.isValid, isTrue);
      expect(s.orderNum, equals(2));
      expect(s.amount, equals(150.0));
      expect(s.txn, isNull); // المبالغ فقط
      expect(s.batchNo, equals('0012'));
      expect(s.passesAgreed, equals(2));
      expect(s.notes, isNotEmpty);
    });

    test('voteOutputReviewReads reports BOTH machines on tied orderNum conflict', () {
      final s = voteOutputReviewReads(
        pageNo: 5,
        sliceNo: 1,
        reads: const [
          OutputReviewCandidate(orderNum: 4, amount: 100.0, pass: 'raw220'),
          OutputReviewCandidate(orderNum: 7, amount: 100.0, pass: 'enh220'),
        ],
      );
      expect(s.unreadable, isTrue);
      expect(s.conflictOrderNums, equals([4, 7]));
      final rows = compareOutputReviewPdfBatches(reviewSlices: [s]);
      expect(rows.map((r) => r.orderNum).toList(), equals([4, 7]));
      expect(rows[0].status, equals(OutputReviewStatus.diff));
      expect(rows[1].status, equals(OutputReviewStatus.diff));
    });

    test('Excel vs PDF unit totals: amounts only, unit total from PDF batches', () {
      final units = compareExcelPdfUnitTotals(
        excelTotals: const {2: 300.0, 3: 500.0, 4: 100.0},
        pdfTotals: const {2: 300.0, 3: 480.0, 4: 100.0},
        warnRows: const {4},
      );
      expect(units[0].status, equals(OutputReviewStatus.matched));
      expect(units[1].status, equals(OutputReviewStatus.diff));
      expect(units[1].diff, equals(20.0));
      // مبلغ مطابق للإكسل = تمام حتى مع ملاحظة قراءة (اتقرت مرة/أغلبية)
      expect(units[2].status, equals(OutputReviewStatus.matched));
    });

    test('compare catches duplicate batchNo inside PDF', () {
      final rows = compareOutputReviewPdfBatches(
        reviewSlices: const [
          OutputReviewSlice(pageNo: 1, sliceNo: 1, orderNum: 3, amount: 100.0, batchNo: '0044', passesAgreed: 2, totalPasses: 2),
          OutputReviewSlice(pageNo: 2, sliceNo: 1, orderNum: 3, amount: 100.0, batchNo: '0044', passesAgreed: 2, totalPasses: 2),
        ],
      );
      expect(rows.first.hasDuplicateBatch, isTrue);
      expect(rows.first.reviewAmount, equals(200.0));
      expect(rows.first.status, equals(OutputReviewStatus.diff));
    });

    test('compare catches wrong date inside PDF', () {
      final rows = compareOutputReviewPdfBatches(
        reviewSlices: const [
          OutputReviewSlice(pageNo: 4, sliceNo: 1, orderNum: 2, amount: 250.0, date: '28.12', passesAgreed: 2, totalPasses: 2),
        ],
        expectedDate: '29.12',
      );
      expect(rows.first.hasWrongDate, isTrue);
      expect(rows.first.status, equals(OutputReviewStatus.diff));
    });

    test('readExcelUnitTotals reads amount column D only from xlsx', () {
      final arc = Archive();
      final wb = utf8.encode(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<workbook><sheets><sheet name="Sheet1" sheetId="1" r:id="rId1"/></sheets></workbook>',
      );
      final sheet = utf8.encode(
        '<?xml version="1.0" encoding="UTF-8"?>'
        '<worksheet><sheetData>'
        '<row r="2"><c r="C2"><v>3</v></c><c r="D2"><v>1234.50</v></c></row>'
        '<row r="3"><c r="C3"><v>2</v></c><c r="D3"><v>500.25</v></c></row>'
        '</sheetData></worksheet>',
      );
      arc.addFile(ArchiveFile('xl/workbook.xml', wb.length, wb));
      arc.addFile(ArchiveFile('xl/worksheets/sheet1.xml', sheet.length, sheet));
      final bytes = ZipEncoder().encode(arc)!;
      final tmp = File('${Directory.systemTemp.path}/pos2_blind_test.xlsx');
      tmp.writeAsBytesSync(bytes);
      try {
        final data = readExcelUnitTotals(tmp);
        expect(data, isNotNull);
        expect(data![2], equals(1234.5));
        expect(data[3], equals(500.25));
      } finally {
        if (tmp.existsSync()) tmp.deleteSync();
      }
    });
  });
}
