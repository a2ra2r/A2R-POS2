import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart' hide Text;
import 'package:flutter/widgets.dart' as w show Text;
import 'package:flutter/services.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:permission_handler/permission_handler.dart';
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await appSettings.load();
  await prepareDefaultFiles();
  migrateCountDefaultsV2();
  FlutterError.onError = (d) {
    _dbg(
      'FLUTTER_ERROR ${d.exceptionAsString()}\n${(d.stack?.toString() ?? '').split('\n').take(8).join('\n')}',
    );
    FlutterError.presentError(d);
  };
  // v116: لو عنصر واحد وقع وهو بيتبني، يظهر مكانه كارت صغير «تعذر عرض العنصر» بدل ما الشاشة كلها
  // تبقى رمادي (الخطأ نفسه بيتكتب في id_debug.txt من FlutterError.onError اللي فوق).
  ErrorWidget.builder = _safeErrorCard;
  WidgetsBinding.instance.platformDispatcher.onError = (e, st) {
    _dbg('UNCAUGHT $e\n$st');
    return true;
  };
  runApp(const PosApp());
}

// v116: بديل الصندوق الرمادي بتاع Flutter: كارت صغير محدود الارتفاع (جوه اللستة مايبقاش 100000 بكسل)
String _lastItemErr = '';
bool _pdfSrcOpenG = false; // v116: كارت «مصدر الـ PDF» في مراجعة الباتش مفتوح/مقفول (للجلسة بس)
Widget _safeErrorCard(FlutterErrorDetails d) {
  final m = d.exceptionAsString();
  if (m != _lastItemErr) {
    _lastItemErr = m;
    _dbg('ITEM_BUILD_ERROR $m');
  }
  return Directionality(
    textDirection: TextDirection.rtl,
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 48),
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 2),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        decoration: BoxDecoration(
          color: const Color(0x22FF9800),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0x88FF9800)),
        ),
        alignment: Alignment.center,
        child: const FittedBox(
          fit: BoxFit.scaleDown,
          child: w.Text(
            '⚠️ تعذر عرض العنصر',
            style: TextStyle(fontSize: 13, color: Color(0xFFFF9800)),
          ),
        ),
      ),
    ),
  );
}

// بيختار DPI بحيث الضلع الأطول ما يزيدش عن ~2500 بكسل (PDF الممسوح بيبقى مقاسه كبير وبيخلّي الذاكرة تخلص)
Future<double> _safeDpi(Uint8List bytes, int pageIdx, double wanted) async {
  try {
    await for (final p in Printing.raster(bytes, pages: [pageIdx], dpi: 72)) {
      final side = math.max(p.width, p.height).toDouble();
      if (side <= 0) return wanted;
      final d = 72.0 * 2500.0 / side;
      return d < wanted ? (d < 72 ? 72 : d) : wanted;
    }
  } catch (_) {}
  return wanted;
}

bool _hasPdfHeader(File f) {
  try {
    final raf = f.openSync();
    final h = raf.readSync(5);
    raf.closeSync();
    return String.fromCharCodes(h) == '%PDF-';
  } catch (_) {
    return false;
  }
}

// تاريخ إيصال في المستقبل = قراءة غلط
bool _plausibleDay(String? d, String? m) {
  if (d == null || m == null) return true;
  final di = int.tryParse(d), mi = int.tryParse(m);
  if (di == null || mi == null) return false;
  final n = DateTime.now();
  final dt = DateTime(n.year, mi, di);
  return !dt.isAfter(
    DateTime(n.year, n.month, n.day).add(const Duration(days: 1)),
  );
}

// قراءة مقطوعة للتاريخ (1.11 بدل 18.11): نفس الشهر واليوم المقروء بداية اليوم الأغلب
bool _truncatedDay(String a, String main) {
  final pa = a.split('.'), pm = main.split('.');
  if (pa.length != 2 || pm.length != 2) return false;
  return pa[1] == pm[1] &&
      pa[0].length < pm[0].length &&
      pm[0].startsWith(pa[0]);
}

// مسار صورة السيستم (لو اتنقلت أو المسار القديم مش محفوظ بندوّر في فولدر الصور)
String? _sysImagePath(SysTotal s) {
  final cands = <String>[
    if (s.path.isNotEmpty) s.path,
    '$rawImagesDir/${s.file}',
    '$rawImagesDir/wa_${s.file}',
  ];
  for (final p in cands) {
    try {
      if (File(p).existsSync()) return p;
    } catch (_) {}
  }
  return null;
}

// يفتح صورة السيستم بحجم كبير (زوم)
void _openSysImage(BuildContext c, String path) {
  Navigator.push(
    c,
    MaterialPageRoute(
      builder: (_) => ReceiptZoomPage(
        path: path,
        title: _l(c, 'صورة السيستم', 'System image'),
      ),
    ),
  );
}

bool _pageEnd(Object e) => e.toString().contains('Invalid page index');

// قراءة OCR بحد أقصى للوقت: لو ML Kit علّق على صفحة، الصفحة دي بس بتفشل والعد بيكمّل
Future<RecognizedText> _ocr(TextRecognizer rec, String path, {int secs = 90}) =>
    rec
        .processImage(InputImage.fromFilePath(path))
        .timeout(Duration(seconds: secs));

// سجل تشخيصي بيتكتب في id_debug.txt (بيساعد نعرف ليه ملف اتخطّى أو التطبيق خرج)
void _dbg(String m) {
  try {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    File('$baseDir/id_debug.txt')
        .writeAsStringSync('[$t] $m\n', mode: FileMode.append);
  } catch (_) {}
}

// ملف التقفيل اللي التطبيق نفسه بيطلّعه (الاسكندريه 5.11.pdf) بس، مش أي اسم بيبدأ بـ "الاسكندريه"
bool _isAppReportName(String n) => RegExp(
  r'^الاسكندريه\s*(\d{1,2}[.\-_]\d{1,2}|اليوم)(?:_v[1-9]\d*|\s*\(\d+\))?\.pdf$',
).hasMatch(_normAr(n));

// ───────── عناصر واجهة مدمجة (علشان الشاشة ما تبقاش زحمة) ─────────
Widget _mini(
  IconData icon,
  String label,
  VoidCallback? onPressed, {
  bool filled = false,
}) {
  const pad = WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12));
  const size = WidgetStatePropertyAll(Size(0, 36));
  const txt = WidgetStatePropertyAll(TextStyle(fontSize: kFsMd));
  final st = const ButtonStyle(
    padding: pad,
    minimumSize: size,
    textStyle: txt,
    visualDensity: VisualDensity.compact,
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );
  final ic = Icon(icon, size: 18);
  return filled
      ? FilledButton.tonalIcon(
          onPressed: onPressed,
          icon: ic,
          label: Text(label),
          style: st,
        )
      : OutlinedButton.icon(
          onPressed: onPressed,
          icon: ic,
          label: Text(label),
          style: st,
        );
}

// ───────── شرائح المصدر / الفترة / الإخراج (بدل القسم القابل للفتح) ─────────
// كل شريحة بتفتح قايمة سفلية. مستخدمة في تاب التقفيل وتاب إيصالات الدفع.
Future<void> _sheet(BuildContext context, String title, List<Widget> children) {
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (c) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Text(
                title,
                style: const TextStyle(
                  fontSize: kFsLg,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
            ...children,
          ],
        ),
      ),
    ),
  );
}

Widget _choiceTile(
  BuildContext c, {
  required bool selected,
  required String title,
  String? subtitle,
  required VoidCallback onTap,
  IconData? icon,
}) {
  final cs = Theme.of(c).colorScheme;
  return ListTile(
    leading: Icon(
      selected ? Icons.radio_button_checked : Icons.radio_button_unchecked,
      color: selected ? cs.primary : cs.onSurfaceVariant,
    ),
    title: Row(
      children: [
        if (icon != null) ...[Icon(icon, size: 18), const SizedBox(width: 6)],
        Flexible(child: Text(title)),
      ],
    ),
    subtitle: subtitle == null
        ? null
        : Text(
            subtitle,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            textDirection: TextDirection.ltr,
            style: const TextStyle(fontSize: kFsSm),
          ),
    onTap: onTap,
  );
}

Widget _sourceChips(
  BuildContext context, {
  required bool busy,
  required int days,
  required void Function(int) onDays,
  required String periodLabel,
  required String? sourcePath, // null = واتساب (تلقائي)
  required VoidCallback onPickSource,
  required VoidCallback onUseWhatsApp,
}) {
  final cs = Theme.of(context).colorScheme;
  final customSrc = sourcePath != null;

  Widget chip(
    IconData icon,
    String label,
    bool highlight,
    VoidCallback onTap,
  ) => ActionChip(
    avatar: Icon(icon, size: 18),
    label: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: kFsMd),
          ),
        ),
        const SizedBox(width: 2),
        const Icon(Icons.arrow_drop_down, size: 18),
      ],
    ),
    backgroundColor: highlight ? cs.secondaryContainer : null,
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    onPressed: busy ? null : onTap,
  );

  void srcSheet() => _sheet(context, _l(context, 'المصدر', 'Source'), [
    Builder(
      builder: (c) => _choiceTile(
        c,
        selected: !customSrc,
        icon: Icons.chat,
        title: _l(c, 'واتساب (تلقائي)', 'WhatsApp (auto)'),
        onTap: () {
          Navigator.pop(c);
          if (customSrc) onUseWhatsApp();
        },
      ),
    ),
    Builder(
      builder: (c) => _choiceTile(
        c,
        selected: customSrc,
        icon: Icons.folder_open,
        title: customSrc
            ? _l(c, 'فولدر تاني', 'Another folder')
            : _l(c, 'فولدر تاني…', 'Another folder…'),
        subtitle: sourcePath,
        onTap: () {
          Navigator.pop(c);
          onPickSource();
        },
      ),
    ),
  ]);

  void periodSheet() => _sheet(context, _l(context, 'الفترة', 'Period'), [
    for (final o in const [
      [0, 'اليوم', 'Today'],
      [1, 'يومين', '2 days'],
      [2, '3 أيام', '3 days'],
      [-1, 'الكل', 'All'],
    ])
      Builder(
        builder: (c) => _choiceTile(
          c,
          selected: days == o[0],
          title: _l(c, o[1] as String, o[2] as String),
          onTap: () {
            Navigator.pop(c);
            onDays(o[0] as int);
          },
        ),
      ),
  ]);

  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Wrap(
      spacing: 6,
      runSpacing: 0,
      children: [
        chip(
          customSrc ? Icons.folder_open : Icons.chat,
          customSrc ? baseName(sourcePath!) : _l(context, 'واتساب', 'WhatsApp'),
          customSrc,
          srcSheet,
        ),
        chip(Icons.date_range, periodLabel, false, periodSheet),
      ],
    ),
  );
}

// كارت فولدر الإخراج: أيقونة ملوّنة + اسم الفولدر + شارة "افتراضي" + زر فتح
Widget _outputCard(
  BuildContext context, {
  required bool busy,
  required String outPath,
  required bool outIsDefault,
  required VoidCallback onPickOut,
  required VoidCallback onUseDefaultOut,
  required VoidCallback onOpenOut,
}) {
  final cs = Theme.of(context).colorScheme;
  void outSheet() =>
      _sheet(context, _l(context, 'فولدر الإخراج', 'Output folder'), [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          child: SelectableText(
            outPath,
            textDirection: TextDirection.ltr,
            style: const TextStyle(fontSize: kFsSm),
          ),
        ),
        Builder(
          builder: (c) => ListTile(
            leading: const Icon(Icons.edit_location_alt_outlined),
            title: Text(_l(c, 'تغيير الفولدر', 'Change folder')),
            onTap: () {
              Navigator.pop(c);
              onPickOut();
            },
          ),
        ),
        if (!outIsDefault)
          Builder(
            builder: (c) => ListTile(
              leading: const Icon(Icons.settings_backup_restore),
              title: Text(
                _l(c, 'رجوع للفولدر الافتراضي', 'Back to default folder'),
              ),
              onTap: () {
                Navigator.pop(c);
                onUseDefaultOut();
              },
            ),
          ),
      ]);
  return Card(
    margin: const EdgeInsets.only(top: 2, bottom: 4),
    elevation: 0,
    color: cs.surfaceContainerHighest.withAlpha(110),
    clipBehavior: Clip.antiAlias,
    child: InkWell(
      onTap: busy ? null : outSheet,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(
          children: [
            CircleAvatar(
              radius: 18,
              backgroundColor: cs.primaryContainer,
              child: Icon(
                Icons.drive_file_move_outline,
                size: 20,
                color: cs.onPrimaryContainer,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    _l(context, 'فولدر الإخراج', 'Output folder'),
                    style: TextStyle(fontSize: kFsXs, color: cs.onSurfaceVariant),
                  ),
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          baseName(outPath),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textDirection: TextDirection.ltr,
                          style: const TextStyle(
                            fontSize: kFsMd,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      if (outIsDefault) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: _tintBg(context, kOk),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            _l(context, 'افتراضي', 'Default'),
                            style: TextStyle(
                              fontSize: kFsXs,
                              color: _tintFg(context, kOk),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
            IconButton.filledTonal(
              tooltip: _l(context, 'فتح الفولدر', 'Open folder'),
              icon: const Icon(Icons.open_in_new, size: 18),
              visualDensity: VisualDensity.compact,
              onPressed: busy ? null : onOpenOut,
            ),
            const SizedBox(width: 2),
            TextButton(
              onPressed: busy ? null : outSheet,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              child: Text(_l(context, 'تغيير', 'Change')),
            ),
          ],
        ),
      ),
    ),
  );
}

// كارت الإعدادات مطوي في سطر ملخّص واحد (المصدر • الفترة • المخرجات) وبالضغط عليه يفتح بكل الإعدادات
Widget _settingsCollapsed(
  BuildContext context,
  String summary,
  List<Widget> children,
) {
  final cs = Theme.of(context).colorScheme;
  return Container(
    margin: const EdgeInsets.only(bottom: 6),
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(14),
      border: Border.all(color: cs.outlineVariant),
    ),
    child: Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        // v116: مفتاح خاص بيه في الـ PageStorage. من غيره كان بيقرا مكان السكرول (رقم) بتاع
        // لستة التقفيل (PageStorageKey بتاعها) على إنه «مفتوح/مقفول» لما يرجع يتبني بعد النزول والطلوع
        // → type 'double' is not a subtype of 'bool?' → الشاشة كلها رمادي.
        key: const PageStorageKey<String>('pos2-settings-collapsed'),
        tilePadding: const EdgeInsets.symmetric(horizontal: 10),
        childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
        dense: true,
        maintainState: true,
        shape: const Border(),
        collapsedShape: const Border(),
        leading: Container(
          width: 30,
          height: 30,
          decoration: BoxDecoration(
            color: cs.primary.withAlpha(34),
            borderRadius: BorderRadius.circular(9),
          ),
          child: Icon(Icons.tune_rounded, size: 18, color: cs.primary),
        ),
        title: Text(
          summary,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: kFsSm, fontWeight: FontWeight.w500),
        ),
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ],
      ),
    ),
  );
}

Widget _switchRow(String label, bool v, void Function(bool)? onChanged) =>
    SwitchListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      contentPadding: EdgeInsets.zero,
      title: Text(label, style: const TextStyle(fontSize: kFsMd)),
      value: v,
      onChanged: onChanged,
    );

// قايمة طرق العد: مطوية، بتفتحها بالضغط وتختار اللي عايزه. الديفولت = الأسرع (سريع متوازي).
Widget _countMethodsPanel({
  required bool busy,
  required VoidCallback onChanged,
}) {
  Widget radio(String label, String sub, bool sel, VoidCallback onTap) =>
      ListTile(
        dense: true,
        visualDensity: VisualDensity.compact,
        contentPadding: EdgeInsets.zero,
        enabled: !busy,
        leading: Icon(
          sel ? Icons.radio_button_checked : Icons.radio_button_unchecked,
          size: 20,
        ),
        title: Text(label, style: const TextStyle(fontSize: kFsMd)),
        subtitle: sub.isEmpty
            ? null
            : Text(sub, style: const TextStyle(fontSize: kFsXs)),
        onTap: busy
            ? null
            : () {
                onTap();
                onChanged();
              },
      );
  Widget chk(String label, String sub, bool v, void Function(bool) set) =>
      CheckboxListTile(
        dense: true,
        visualDensity: VisualDensity.compact,
        contentPadding: EdgeInsets.zero,
        controlAffinity: ListTileControlAffinity.leading,
        title: Text(label, style: const TextStyle(fontSize: kFsMd)),
        subtitle: sub.isEmpty
            ? null
            : Text(sub, style: const TextStyle(fontSize: kFsXs)),
        value: v,
        onChanged: busy
            ? null
            : (x) {
                set(x ?? false);
                onChanged();
              },
      );
  Widget head(String t) => Padding(
    padding: const EdgeInsets.only(top: 8, bottom: 2),
    child: Text(
      t,
      style: const TextStyle(fontSize: kFsSm, fontWeight: FontWeight.bold),
    ),
  );
  const engines = <String>['سريع متوازي', 'سريع عادي', 'دقيق'];
  return Builder(
    builder: (context) => Theme(
      data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
      child: ExpansionTile(
        key: const PageStorageKey<String>('pos2-count-methods'), // v116: نفس سبب الشاشة الرمادي
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 8),
        dense: true,
        title: Text(
          'طرق العد • ${engines[countEngine]} • طريقة $countMethod',
          style: const TextStyle(fontSize: kFsMd),
        ),
        children: [
          head('محرك العد (اختار واحد)'),
          radio(
            '⚡ سريع متوازي (الأسرع - الافتراضي)',
            'بيقرا صفحتين مع بعض من صور الـ PDF مباشرة',
            countEngine == 0,
            () => setCountEngine(0),
          ),
          radio(
            'سريع عادي',
            'نفس السريع بس صفحة ورا صفحة (أخف على الذاكرة)',
            countEngine == 1,
            () => setCountEngine(1),
          ),
          if (countEngine == 0)
            chk(
              '3 قرّايين بدل 2 (تجريبي)',
              'أسرع على الموبايلات القوية، وبياخد ذاكرة أكتر. لو التطبيق قفل شيله',
              par3Count,
              setPar3Count,
            ),
          head('العدد المعروض بيتحسب بـ (اختار واحدة)'),
          radio(
            'طريقة 3: تسلسل رأسي (الافتراضية)',
            'شعار ← Terminal ← RRN ← AMOUNT ← Approved',
            countMethod == 3,
            () => setCountMethod(3),
          ),
          radio(
            'طريقة 2: علامات الدفع بس',
            'RRN / AMOUNT / Approved',
            countMethod == 2,
            () => setCountMethod(2),
          ),
          radio(
            'طريقة 1: أكبر علامة',
            'أكتر علامة متكررة في كل عمود',
            countMethod == 1,
            () => setCountMethod(1),
          ),
          head('إضافات (علّم على اللي عايزه)'),
          chk(
            'تدقيق مزدوج لآخر صفحة',
            'قراءة تانية بصورة محسّنة - أدق وأبطأ شوية',
            dualCount,
            (v) {
              dualCount = v;
              _saveCfgKey('dualCount', v);
            },
          ),
          chk(
            'إعادة فحص الصفحات المشكوك فيها',
            'إزالة الخط الأحمر + عدّ المستطيلات (بتشتغل بس لما الطرق تختلف)',
            redFixCount,
            setRedFixCount,
          ),
          chk(
            'حماية الزيادة (+1)',
            'صفحة كاملة عددها أكتر بواحد والعلامات متفقة على الأقل = بتتصحح',
            consensusGuard,
            setConsensusGuard,
          ),
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton.icon(
              onPressed: busy
                  ? null
                  : () {
                      resetCountDefaults();
                      onChanged();
                    },
              icon: const Icon(Icons.restart_alt, size: 18),
              label: const Text(
                'رجوع للإعدادات الافتراضية',
                style: TextStyle(fontSize: kFsSm),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

Widget _statusBox(String text) => Builder(
  builder: (c) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
    decoration: BoxDecoration(
      color: Theme.of(c).colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Theme.of(c).colorScheme.outlineVariant),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(
            Icons.info_outline_rounded,
            size: 16,
            color: Theme.of(c).colorScheme.primary,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(child: Text(text, style: const TextStyle(fontSize: kFsSm))),
      ],
    ),
  ),
);

// ───────── نقل/نسخ ملفات لفولدر بيختاره المستخدم من متصفح ملفات التليفون ─────────
// بيرجّع خريطة (المسار القديم ← الجديد) للملفات اللي اتنقلت/اتنسخت، أو null لو اتلغى
String _todayFolderName() {
  final n = DateTime.now();
  return '${n.day}.${n.month}';
}

Future<Map<String, String>?> transferFilesViaPicker(
  BuildContext context,
  List<String> paths, {
  String? forceMode,
  bool allowMove = true,
}) async {
  final existing = paths.where((p) => File(p).existsSync()).toList();
  if (existing.isEmpty) {
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('مفيش ملفات جاهزة للنقل.')));
    return null;
  }
  final mode =
      forceMode ??
      await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('نقل الملفات'),
          content: Text(
            '${existing.length} ملف. اختار مكان من التليفون، وهيتعمل فيه فولدر بتاريخ النهارده (${_todayFolderName()}) والملفات تتحط جواه.'
            '${allowMove ? '' : '\n\nالنقل هيتفعل لما العد يخلص. دلوقتي النسخ بس.'}',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('إلغاء'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(c, 'copy'),
              child: const Text('نسخ'),
            ),
            FilledButton(
              onPressed: allowMove ? () => Navigator.pop(c, 'move') : null,
              child: const Text('نقل'),
            ),
          ],
        ),
      );
  if (mode == null) return null;
  try {
    if (!await Permission.manageExternalStorage.isGranted) {
      await Permission.manageExternalStorage.request();
    }
  } catch (_) {}
  if (!context.mounted) return null;
  String? dir;
  var fallback = false;
  try {
    final handlers = _toHandlers(
      await _chan.invokeMethod<List<dynamic>>('folderPickHandlers'),
    );
    if (!context.mounted) return null;
    final picked = await chooseHandler(
      context,
      title: 'افتح بإيه عشان تختار الفولدر؟ (فيه زر إنشاء فولدر جديد)',
      handlers: handlers,
      prefKey: 'dest_folder_picker',
      systemOption: <String, String>{
        'pkg': '',
        'cls': '',
        'kind': 'tree',
        'label': 'متصفح ملفات النظام',
      },
    );
    if (picked == null) return null;
    final r = await _chan.invokeMethod<String>('pickFolderWith', {
      'pkg': picked['pkg'] ?? '',
      'cls': picked['cls'] ?? '',
    });
    if (r == null || r == '?') {
      fallback = true;
    } else if (r.isEmpty) {
      return null; // اتلغى
    } else {
      dir = r;
    }
  } catch (_) {
    fallback = true;
  }
  if (fallback) {
    if (!context.mounted) return null;
    dir = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => FolderPicker(start: root)),
    );
  }
  if (dir == null) return null;
  // فولدر بتاريخ النهارده (مثلاً 14.11) جوا المكان اللي اخترته، والملفات بتتحط جواه
  final folderName = _todayFolderName();
  try {
    final sub = Directory('$dir/$folderName');
    if (!sub.existsSync()) sub.createSync(recursive: true);
    dir = sub.path;
  } catch (_) {}
  final done = <String, String>{};
  var failed = 0;
  for (final p in existing) {
    try {
      final name = baseName(p);
      var dot = name.lastIndexOf('.');
      final stem = dot > 0 ? name.substring(0, dot) : name;
      final ext = dot > 0 ? name.substring(dot) : '';
      var dst = File('$dir/$name');
      var k = 2;
      while (dst.existsSync()) {
        dst = File('$dir/${stem}_$k$ext');
        k++;
      }
      if (dst.path == p) continue;
      await File(p).copy(dst.path);
      if (mode == 'move') {
        try {
          File(p).deleteSync();
        } catch (_) {}
      }
      done[p] = dst.path;
    } catch (_) {
      failed++;
    }
  }
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${mode == 'move' ? 'اتنقل' : 'اتنسخ'} ${done.length} ملف لفولدر $folderName${failed > 0 ? ' • فشل $failed' : ''}',
        ),
      ),
    );
  }
  return done;
}

Widget _bottomBar(Widget button, {bool busy = false, double? progress}) =>
    Builder(
      builder: (c) => Material(
        color: Theme.of(c).colorScheme.surface,
        elevation: 0,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (busy)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      minHeight: 4,
                      value: (progress ?? 0) > 0 ? progress : null,
                    ),
                  ),
                ),
              SizedBox(height: 50, width: double.infinity, child: button),
            ],
          ),
        ),
      ),
    );

// ───────── عناصر موحّدة بين تاب التقفيل وتاب إيصالات الدفع ─────────

// الشريط السفلي: [فحص التاب ده] + [فحص الكل]، وبيتحوّل لزرار إيقاف وقت الشغل
Widget _scanBar({
  required bool busy,
  required bool stopReq,
  required VoidCallback onStop,
  required String thisLabel,
  required VoidCallback onScanThis,
  double? progress,
}) => ValueListenableBuilder<int>(
  valueListenable: chainStep,
  builder: (c, step, _) {
    final Widget child;
    if (busy) {
      final stepTxt = step == 1
          ? ' • التقفيل (1 من 2)'
          : step == 2
          ? ' • إيصالات الدفع (2 من 2)'
          : '';
      final pct = (progress != null && progress > 0)
          ? ' • ${(progress * 100).round()}%'
          : '';
      child = FilledButton.icon(
        onPressed: stopReq ? null : onStop,
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 50),
          backgroundColor: Theme.of(c).colorScheme.error,
          foregroundColor: Theme.of(c).colorScheme.onError,
        ),
        icon: const Icon(Icons.stop),
        label: Text(stopReq ? 'جاري الإيقاف...' : 'إيقاف$stepTxt$pct'),
      );
    } else {
      child = Row(
        children: [
          Expanded(
            flex: 1,
            child: FilledButton.icon(
              onPressed: chainRunning ? null : onScanThis,
              style: FilledButton.styleFrom(
                minimumSize: const Size(0, 50),
                textStyle: const TextStyle(
                  fontSize: kFsMd,
                  fontWeight: FontWeight.w700,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              icon: const Icon(Icons.play_arrow_rounded, size: 26),
              label: Text(thisLabel),
            ),
          ),
          const SizedBox(width: 8),
          SizedBox(
            width: 84,
            child: OutlinedButton(
              onPressed: (chainRunning || homeBusyG || machBusyG)
                  ? null
                  : () => runAllScans(),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(0, 50),
                padding: const EdgeInsets.symmetric(horizontal: 4),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.playlist_play, size: 22),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: const Text(
                      'فحص الكل',
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: kFsXs,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }
    return _bottomBar(child, busy: busy, progress: progress);
  },
);

// قايمة ⋮ الموحّدة (المظهر، الخلفية، الصيانة، الإصدار)
Widget _moreMenu(BuildContext context, {required bool busy}) {
  final ar = AppSettings.of(context).isAr;
  return PopupMenuButton<String>(
    tooltip: tr('المزيد'),
    onSelected: (v) {
      if (v == 'appearance') {
        showAppearanceSheet(context);
      } else if (v == 'battery') {
        askBatteryExempt(force: true);
      } else if (v == 'resetApps') {
        resetDefaultHandlers(context);
      } else if (v == 'resetSettings') {
        resetAllSettings(context);
      } else if (v == 'reconcile') {
        Navigator.of(context)
            .push(MaterialPageRoute(builder: (_) => const ReconcilePage()));
      } else if (v == 'machinesMgr') {
        Navigator.of(
          context,
        ).push(MaterialPageRoute(builder: (_) => const MachinesManagerPage()));
      } else if (v == 'autolog') {
        showAutoLog(context);
      } else if (v == 'wipe') {
        wipeEverything(context);
      } else if (v == 'update') {
        updManualCheck(context);
      }
    },
    // v115: كل عنصر بأيقونة من نفس الستايل، ومجموعات بفواصل، والمسح والريسيت تحت خالص بالأحمر
    itemBuilder: (_) => [
      if (MediaQuery.sizeOf(context).width < 400)
        _menuItem(
          context,
          'appearance',
          Icons.palette_outlined,
          ar ? 'المظهر واللغة' : 'Theme & language',
        ),
      _menuItem(
        context,
        'reconcile',
        Icons.table_view_outlined,
        ar ? 'جدول المطابقة (3 في 1)' : '3-in-1 Reconciliation',
      ),
      _menuItem(
        context,
        'autolog',
        Icons.history,
        ar ? 'سجل الفحص' : 'Scan log',
      ),
      const PopupMenuDivider(),
      _menuItem(
        context,
        'machinesMgr',
        Icons.point_of_sale_outlined,
        ar ? 'إدارة الماكينات' : 'Manage machines',
        enabled: !busy,
      ),
      const PopupMenuDivider(),
      _menuItem(
        context,
        'battery',
        Icons.battery_saver_outlined,
        ar ? 'السماح بالعمل في الخلفية' : 'Allow background running',
      ),
      _menuItem(
        context,
        'resetApps',
        Icons.open_in_new,
        ar ? 'إعادة اختيار تطبيقات الفتح' : 'Reset default apps',
      ),
      _menuItem(
        context,
        'update',
        Icons.system_update_outlined,
        ar ? 'دوّر على تحديث' : 'Check for update',
      ),
      PopupMenuItem(
        enabled: false,
        height: 36,
        child: Text(
          'الإصدار $kAppVersion',
          style: const TextStyle(fontSize: kFsXs),
        ),
      ),
      const PopupMenuDivider(),
      _menuItem(
        context,
        'resetSettings',
        Icons.settings_backup_restore,
        ar ? 'رجّع كل الإعدادات للافتراضي' : 'Reset all settings to default',
        enabled: !busy,
        danger: true,
      ),
      _menuItem(
        context,
        'wipe',
        Icons.cleaning_services_outlined,
        ar ? 'مسح كل حاجة (كاش + مؤقت)' : 'Wipe everything (cache + temp)',
        enabled: !busy,
        danger: true,
      ),
    ],
  );
}

// v115: عنصر قايمة ⋮ بأيقونة موحّدة (danger = أحمر للمسح والريسيت)
PopupMenuItem<String> _menuItem(
  BuildContext context,
  String value,
  IconData icon,
  String label, {
  bool enabled = true,
  bool danger = false,
}) {
  final cs = Theme.of(context).colorScheme;
  final col = !enabled
      ? Theme.of(context).disabledColor
      : (danger ? cs.error : cs.onSurface);
  return PopupMenuItem<String>(
    value: value,
    enabled: enabled,
    child: Row(
      children: [
        Icon(icon, size: 20, color: danger && enabled ? cs.error : cs.onSurfaceVariant),
        const SizedBox(width: 12),
        Flexible(
          child: w.Text(label, style: TextStyle(color: col)),
        ),
      ],
    ),
  );
}

// بلاطة إجراء مدمجة (أيقونة + اسم). primary = إجراء أساسي بتمييز لوني؛ غير كده إجراء ثانوي هادي.
Widget _quickBtnG(
  BuildContext context,
  IconData icon,
  String label,
  VoidCallback? onTap, {
  bool primary = false,
  bool big = false, // v115: بلاطة أكبر للشبكة 3×2 في صفحة التقفيل
}) {
  final cs = Theme.of(context).colorScheme;
  final en = onTap != null;
  final fg = !en
      ? Theme.of(context).disabledColor
      : (primary ? cs.primary : cs.onSurface);
  return Expanded(
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Material(
        color: !en
            ? Colors.transparent
            : (primary ? cs.primary.withAlpha(30) : cs.surfaceContainerHigh),
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            height: big ? 66 : 54,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: big ? 26 : 21, color: fg),
                  SizedBox(height: big ? 5 : 3),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      label,
                      maxLines: 1,
                      style: TextStyle(
                        fontSize: big ? kFsMd - 1 : kFsXs,
                        fontWeight: big ? FontWeight.w600 : FontWeight.w500,
                        color: fg,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

// فاصل رأسي رفيع بين مجموعات الأزرار
Widget _actionDivider() => Builder(
  builder: (c) => Container(
    width: 1,
    height: 30,
    margin: const EdgeInsets.symmetric(horizontal: 3),
    color: Theme.of(c).colorScheme.outlineVariant,
  ),
);

// لوح الأزرار الموحّد: كل البلاطات في كارت واحد هادي بدل أزرار كبيرة منفصلة
Widget _actionRow(List<Widget> kids) => Builder(
  builder: (c) {
    final cs = Theme.of(c).colorScheme;
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Row(children: kids),
    );
  },
);

// v115: chip حالة الإيصال (تمام / مراجعة / مستبعد / ناقص)
Widget _statusPill(BuildContext context, String label, MaterialColor m) =>
    Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: _tintBg(context, m, soft: true),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: _tintBorder(context, m).withAlpha(150)),
      ),
      child: w.Text(
        label,
        style: TextStyle(
          fontSize: kFsXs,
          fontWeight: FontWeight.w700,
          color: _tintFg(context, m),
        ),
      ),
    );

// v115: نفس لوح الأزرار بس شبكة صفوف (3 في كل صف) بدل صف واحد زحمة
Widget _actionGrid(List<Widget> kids, {int perRow = 3}) => Builder(
  builder: (c) {
    final cs = Theme.of(c).colorScheme;
    final rows = <Widget>[];
    for (var i = 0; i < kids.length; i += perRow) {
      final part = kids.sublist(i, math.min(i + perRow, kids.length));
      while (part.length < perRow) {
        part.add(const Expanded(child: SizedBox.shrink()));
      }
      if (rows.isNotEmpty) rows.add(const SizedBox(height: 4));
      rows.add(Row(children: part));
    }
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(children: rows),
    );
  },
);

// تلميح السحب + زرار "الباقي صح" (نفس المكان والشكل في التابين)
Widget _reviewTools(
  BuildContext context, {
  required String hint,
  required int count,
  required bool reviewOnly,
  required bool busy,
  required VoidCallback onRestOk,
}) => Column(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    if (hint.isNotEmpty)
      Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 2),
        child: w.Text(
          hint,
          style: TextStyle(
            fontSize: kFsXs,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    if (reviewOnly && count > 0)
      Padding(
        padding: const EdgeInsets.only(top: 4),
        child: _mini(
          Icons.done_all,
          'الباقي صح ($count)',
          busy ? null : onRestOk,
        ),
      ),
  ],
);

// رقم الإصدار: بييجي من GitHub Actions وقت البناء (APP_VERSION + رقم البناء)
const String kAppVersion = String.fromEnvironment(
  'APP_VERSION',
  defaultValue: 'تجريبي',
);

class PosApp extends StatelessWidget {
  const PosApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appSettings,
      builder: (context, _) => MaterialApp(
        title: kAppName,
        debugShowCheckedModeBanner: false,
        theme: _buildTheme(Brightness.light),
        darkTheme: _buildTheme(Brightness.dark),
        themeMode: appSettings.themeMode,
        builder: (context, child) => _LangScope(
          notifier: appSettings,
          child: Directionality(
            textDirection: appSettings.isAr
                ? TextDirection.rtl
                : TextDirection.ltr,
            child: child!,
          ),
        ),
        home: const RootPage(),
      ),
    );
  }
}

Widget _badged(ValueNotifier<int> n, IconData icon) =>
    ValueListenableBuilder<int>(
      valueListenable: n,
      builder: (_, v, __) =>
          Badge(isLabelVisible: v > 0, label: w.Text('$v'), child: Icon(icon)),
    );

class RootPage extends StatefulWidget {
  const RootPage({super.key});

  @override
  State<RootPage> createState() => _RootPageState();
}

class _RootPageState extends State<RootPage> {
  int tab = 0;

  AppLifecycleListener? _lcl;

  @override
  void initState() {
    super.initState();
    chainStep.addListener(_onChain);
    openReqG.addListener(_onOpenReq);
    _chan.setMethodCallHandler(_onNative);
    _lcl = AppLifecycleListener(
      onResume: () {
        _pullOpen();
        if (mounted) updAutoCheck(context);
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pullOpen();
      if (mounted) updAutoCheck(context);
    });
  }

  @override
  void dispose() {
    chainStep.removeListener(_onChain);
    openReqG.removeListener(_onOpenReq);
    _lcl?.dispose();
    super.dispose();
  }

  Future<dynamic> _onNative(MethodCall call) async {
    if (call.method == 'onOpen') {
      final p = call.arguments;
      if (p is String && p.isNotEmpty) requestOpenG(p);
      try {
        await _chan.invokeMethod(
          'getInitialOpen',
        ); // نمسح الطلب من ناحية أندرويد
      } catch (_) {}
    } else if (call.method == 'onDirChange') {
      final tag = call.arguments;
      if (tag == 'home') homeDirChangedG?.call();
      if (tag == 'mach') machDirChangedG?.call();
    }
    return null;
  }

  Future<void> _pullOpen() async {
    try {
      final p = await _chan.invokeMethod<String>('getInitialOpen');
      if (p != null && p.isNotEmpty) requestOpenG(p);
    } catch (_) {}
  }

  void _onOpenReq() {
    final v = openReqG.value;
    if (v == null || !mounted) return;
    final t = v.startsWith('mach|') ? 1 : 0;
    if (t != tab) setState(() => tab = t);
  }

  // أثناء الفحص الشامل: نفتح التاب اللي شغال دلوقتي
  void _onChain() {
    final s = chainStep.value;
    final t = s == 1 ? 0 : (s == 2 ? 1 : tab);
    if (mounted && t != tab) setState(() => tab = t);
  }

  @override
  Widget build(BuildContext context) {
    AppSettings.of(context);
    return Scaffold(
      body: IndexedStack(
        index: tab,
        children: const [HomePage(), MachinesPage()],
      ),
      bottomNavigationBar: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(
            top: BorderSide(
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
          ),
        ),
        child: NavigationBar(
          height: 66,
          selectedIndex: tab,
          onDestinationSelected: (i) => setState(() => tab = i),
          destinations: [
            NavigationDestination(
              icon: _badged(homeBadge, Icons.receipt_long_outlined),
              selectedIcon: _badged(homeBadge, Icons.receipt_long),
              label: tr('التقفيل'),
            ),
            NavigationDestination(
              icon: _badged(machBadge, Icons.folder_copy_outlined),
              selectedIcon: _badged(machBadge, Icons.folder_copy),
              label: tr('إيصالات الدفع'),
            ),
          ],
        ),
      ),
    );
  }
}

const String kAppName = 'A2R POS';
const String kAppAuthor = 'Ahmed Ramadan - Alexandria';

// ───────────────────── الإعدادات: اللغة + الدارك مود ─────────────────────
class AppSettings extends ChangeNotifier with WidgetsBindingObserver {
  ThemeMode themeMode = ThemeMode.system; // system = حسب النظام
  String? langCode; // null = حسب لغة النظام
  int seedIndex = kDefaultSeed;
  SharedPreferences? _prefs;

  bool get isAr {
    final code =
        langCode ??
        WidgetsBinding.instance.platformDispatcher.locale.languageCode;
    return code == 'ar';
  }

  Future<void> load() async {
    try {
      final p = await SharedPreferences.getInstance();
      _prefs = p;
      final t = p.getString('theme_mode');
      themeMode = t == 'dark'
          ? ThemeMode.dark
          : (t == 'light' ? ThemeMode.light : ThemeMode.system);
      final l = p.getString('lang');
      langCode = (l == 'ar' || l == 'en') ? l : null;
      var sd = p.getInt('theme_pal');
      if (sd == null) {
        sd = migrateOldSeed(p.getInt('seed'));
        await p.setInt('theme_pal', sd);
      }
      seedIndex = (sd >= 0 && sd < kSeeds.length) ? sd : kDefaultSeed;
    } catch (_) {}
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeLocales(List<Locale>? locales) {
    if (langCode == null) notifyListeners(); // بنتبع لغة النظام
  }

  void setLang(String? code) {
    langCode = code;
    try {
      if (code == null) {
        _prefs?.remove('lang');
      } else {
        _prefs?.setString('lang', code);
      }
    } catch (_) {}
    notifyListeners();
  }

  void setMode(ThemeMode m) {
    themeMode = m;
    try {
      _prefs?.setString(
        'theme_mode',
        m == ThemeMode.dark
            ? 'dark'
            : (m == ThemeMode.light ? 'light' : 'system'),
      );
    } catch (_) {}
    notifyListeners();
  }

  void setSeed(int i) {
    seedIndex = i;
    try {
      _prefs?.setInt('theme_pal', i);
    } catch (_) {}
    notifyListeners();
  }

  // أي ويدجت بتنده عليها بتتسجّل وبتتحدّث لوحدها لما اللغة تتغير
  static AppSettings of(BuildContext context) {
    final s = context.dependOnInheritedWidgetOfExactType<_LangScope>();
    return s?.notifier ?? appSettings;
  }
}

final AppSettings appSettings = AppSettings();

// ───────── الثيمات: نفس ألوان A2R SYSTEM (الكونسول الجديد) — 10 ألوان × (فاتح / داكن) = 20 ثيم ─────────
// الافتراضي: ذهبي رملي. «ياقوتي» بقى «أحمر» صريح. الذهبي في الفاتح أغمق سنة (8E6E2C) علشان الكلام الأبيض على الزراير يتقري. الفاتح/الداكن بيتحدد من «المظهر» (تلقائي/فاتح/داكن).
class A2RPal {
  final Color bg, card, sub, text, muted, acc, accHover, onAcc, line, bad, acc2;
  const A2RPal({
    required this.bg,
    required this.card,
    required this.sub,
    required this.text,
    required this.muted,
    required this.acc,
    required this.accHover,
    required this.onAcc,
    required this.line,
    required this.bad,
    required this.acc2,
  });
}

const int kDefaultSeed = 0; // ذهبي رملي
const List<String> kThemeKeys = ['sand', 'graphite', 'sage', 'lav', 'red', 'blue', 'emerald', 'navy', 'burgundy', 'flat'];
const List<A2RPal> kPalDark = [
  A2RPal(bg: Color(0xFF17150F), card: Color(0xFF221F19), sub: Color(0xFF1C1A15), text: Color(0xFFEFE9DC), muted: Color(0xFFA39A87), acc: Color(0xFFD4B56C), accHover: Color(0xFFC6A65B), onAcc: Color(0xFF1A160E), line: Color(0xFF2A2822), bad: Color(0xFFE8938C), acc2: Color(0xFF7FBFB0)),
  A2RPal(bg: Color(0xFF131416), card: Color(0xFF1E2023), sub: Color(0xFF18191C), text: Color(0xFFECEEF1), muted: Color(0xFF9A9FA6), acc: Color(0xFFC9D1DA), accHover: Color(0xFFB6BFC9), onAcc: Color(0xFF15171A), line: Color(0xFF262729), bad: Color(0xFFE8938C), acc2: Color(0xFFD4B56C)),
  A2RPal(bg: Color(0xFF131918), card: Color(0xFF1D2524), sub: Color(0xFF171E1D), text: Color(0xFFE4EBE8), muted: Color(0xFF93A39D), acc: Color(0xFF8CC2B2), accHover: Color(0xFF7AB3A2), onAcc: Color(0xFF0F1A17), line: Color(0xFF262B2A), bad: Color(0xFFE78F8F), acc2: Color(0xFFD9B66E)),
  A2RPal(bg: Color(0xFF151724), card: Color(0xFF1F2232), sub: Color(0xFF191B2A), text: Color(0xFFE6E8F2), muted: Color(0xFF9AA0B8), acc: Color(0xFF98A6E6), accHover: Color(0xFF8796D9), onAcc: Color(0xFF151826), line: Color(0xFF282A36), bad: Color(0xFFEB8C98), acc2: Color(0xFF7FC4B8)),
  A2RPal(bg: Color(0xFF181012), card: Color(0xFF241A1C), sub: Color(0xFF1E1517), text: Color(0xFFF0E6E7), muted: Color(0xFFA8949A), acc: Color(0xFFE53935), accHover: Color(0xFFD32F2F), onAcc: Color(0xFFFFFFFF), line: Color(0xFF2A2325), bad: Color(0xFFF2A07C), acc2: Color(0xFFD4B56C)),
  A2RPal(bg: Color(0xFF10141A), card: Color(0xFF1A2029), sub: Color(0xFF151A22), text: Color(0xFFE6ECF3), muted: Color(0xFF8E9AAB), acc: Color(0xFF6FA3E8), accHover: Color(0xFF5A90D8), onAcc: Color(0xFF0C1420), line: Color(0xFF23272C), bad: Color(0xFFE8938C), acc2: Color(0xFFD4B56C)),
  A2RPal(bg: Color(0xFF0F1512), card: Color(0xFF18211D), sub: Color(0xFF141C18), text: Color(0xFFE3EEE8), muted: Color(0xFF8FA59A), acc: Color(0xFF5FC49A), accHover: Color(0xFF4DB088), onAcc: Color(0xFF0B1811), line: Color(0xFF222825), bad: Color(0xFFE8938C), acc2: Color(0xFFD4B56C)),
  A2RPal(bg: Color(0xFF0E1321), card: Color(0xFF18203A), sub: Color(0xFF131A2C), text: Color(0xFFEAEDF5), muted: Color(0xFF97A0B8), acc: Color(0xFFD4B56C), accHover: Color(0xFFC6A65B), onAcc: Color(0xFF141007), line: Color(0xFF212633), bad: Color(0xFFE8938C), acc2: Color(0xFF7FBFB0)),
  A2RPal(bg: Color(0xFF170E12), card: Color(0xFF25181E), sub: Color(0xFF1E1418), text: Color(0xFFF1E7EA), muted: Color(0xFFAA949C), acc: Color(0xFFD4B56C), accHover: Color(0xFFC6A65B), onAcc: Color(0xFF1A1209), line: Color(0xFF2A2125), bad: Color(0xFFF2A07C), acc2: Color(0xFFE0A3B4)),
  A2RPal(bg: Color(0xFF17150F), card: Color(0xFF1C1A15), sub: Color(0xFF1C1A15), text: Color(0xFFEFE9DC), muted: Color(0xFFA39A87), acc: Color(0xFFD4B56C), accHover: Color(0xFFC6A65B), onAcc: Color(0xFF1A160E), line: Color(0xFF373631), bad: Color(0xFFE8938C), acc2: Color(0xFF7FBFB0)),
];
const List<A2RPal> kPalLight = [
  A2RPal(bg: Color(0xFFF3EFE7), card: Color(0xFFFBF9F5), sub: Color(0xFFF7F4EE), text: Color(0xFF2E2A22), muted: Color(0xFF7A7262), acc: Color(0xFF8E6E2C), accHover: Color(0xFF7A5E25), onAcc: Color(0xFFFFFFFF), line: Color(0xFFDED7CA), bad: Color(0xFFC0605A), acc2: Color(0xFF3C8A7A)),
  A2RPal(bg: Color(0xFFEFF0F2), card: Color(0xFFFCFCFD), sub: Color(0xFFF5F6F7), text: Color(0xFF202326), muted: Color(0xFF686D74), acc: Color(0xFF4F5964), accHover: Color(0xFF434C56), onAcc: Color(0xFFFFFFFF), line: Color(0xFFCFD1D4), bad: Color(0xFFC0605A), acc2: Color(0xFFA7843A)),
  A2RPal(bg: Color(0xFFEEF2F0), card: Color(0xFFFAFCFB), sub: Color(0xFFF4F7F6), text: Color(0xFF22302C), muted: Color(0xFF66756F), acc: Color(0xFF4F8576), accHover: Color(0xFF43725F), onAcc: Color(0xFFFFFFFF), line: Color(0xFFD2DAD6), bad: Color(0xFFC45F5F), acc2: Color(0xFFA27A2E)),
  A2RPal(bg: Color(0xFFEEF0F7), card: Color(0xFFFBFBFE), sub: Color(0xFFF5F5FB), text: Color(0xFF262B3F), muted: Color(0xFF6A7088), acc: Color(0xFF6476C4), accHover: Color(0xFF5466B3), onAcc: Color(0xFFFFFFFF), line: Color(0xFFD5D8E4), bad: Color(0xFFC85B6B), acc2: Color(0xFF2F8576)),
  A2RPal(bg: Color(0xFFF5EEEE), card: Color(0xFFFCF8F8), sub: Color(0xFFF8F2F2), text: Color(0xFF2F2224), muted: Color(0xFF7D6A6D), acc: Color(0xFFD32F2F), accHover: Color(0xFFB71C1C), onAcc: Color(0xFFFFFFFF), line: Color(0xFFE1D0D2), bad: Color(0xFFC46A2F), acc2: Color(0xFF3C8A7A)),
  A2RPal(bg: Color(0xFFEDF1F6), card: Color(0xFFFAFBFD), sub: Color(0xFFF4F6FA), text: Color(0xFF1F2733), muted: Color(0xFF66707E), acc: Color(0xFF2F6DB8), accHover: Color(0xFF285FA3), onAcc: Color(0xFFFFFFFF), line: Color(0xFFCDD6E2), bad: Color(0xFFC0605A), acc2: Color(0xFFA7843A)),
  A2RPal(bg: Color(0xFFEDF3EF), card: Color(0xFFFAFCFB), sub: Color(0xFFF3F7F4), text: Color(0xFF1F2C26), muted: Color(0xFF62736A), acc: Color(0xFF23805C), accHover: Color(0xFF1D6E4F), onAcc: Color(0xFFFFFFFF), line: Color(0xFFCDDCD4), bad: Color(0xFFC0605A), acc2: Color(0xFFA7843A)),
  A2RPal(bg: Color(0xFFEDF0F6), card: Color(0xFFFBFBFD), sub: Color(0xFFF4F5F9), text: Color(0xFF1C2236), muted: Color(0xFF666D84), acc: Color(0xFF8E6E2C), accHover: Color(0xFF7A5E25), onAcc: Color(0xFFFFFFFF), line: Color(0xFFCCD1DD), bad: Color(0xFFC0605A), acc2: Color(0xFF2E4A8A)),
  A2RPal(bg: Color(0xFFF5EEEF), card: Color(0xFFFCF8F9), sub: Color(0xFFF8F2F3), text: Color(0xFF2E2125), muted: Color(0xFF7B6A6F), acc: Color(0xFF8E6E2C), accHover: Color(0xFF7A5E25), onAcc: Color(0xFFFFFFFF), line: Color(0xFFDFCED2), bad: Color(0xFFC0605A), acc2: Color(0xFF8A3A52)),
  A2RPal(bg: Color(0xFFF3EFE7), card: Color(0xFFFFFFFF), sub: Color(0xFFF7F4EE), text: Color(0xFF2E2A22), muted: Color(0xFF7A7262), acc: Color(0xFF8E6E2C), accHover: Color(0xFF7A5E25), onAcc: Color(0xFFFFFFFF), line: Color(0xFFD0C8B8), bad: Color(0xFFC0605A), acc2: Color(0xFF3C8A7A)),
];
// لون الدايرة في اختيار اللون (لون التطبيق في الداكن)
final List<Color> kSeeds = [for (final p in kPalDark) p.acc];
const List<String> kSeedNamesAr = ['ذهبي رملي', 'جرافيت فضي', 'مريمية', 'لافندر', 'أحمر', 'أزرق', 'زمردي', 'كحلي ذهبي', 'نبيتي ذهبي', 'ذهبي رملي مُصمت'];
const List<String> kSeedNamesEn = ['Sand gold', 'Graphite silver', 'Sage', 'Lavender', 'Red', 'Blue', 'Emerald', 'Navy gold', 'Burgundy gold', 'Sand gold flat'];

// النسخ القديمة كانت بتحفظ 'seed' (7 ألوان Material). بنحوّلها لأقرب ثيم مرة واحدة.
// 6 = لون A2R الأزرق اللي كان الافتراضي (وزرار «رجّع الإعدادات» كان بيحفظه) → الافتراضي الجديد ذهبي رملي.
const Map<int, int> kOldSeedToTheme = {0: 2, 1: 5, 2: 3, 3: 6, 4: 0, 5: 3, 6: 0};
int migrateOldSeed(int? old) => old == null ? kDefaultSeed : (kOldSeedToTheme[old] ?? kDefaultSeed);

// ───────── حالة مشتركة بين التابين ─────────
final ValueNotifier<Map<int, int>> closingTxn = ValueNotifier<Map<int, int>>(
  <int, int>{},
); // رقم الماكينة -> عدد معاملات الباتش
final ValueNotifier<int> settingsResetSignal = ValueNotifier<int>(
  0,
); // بيتغير لما "رجّع كل الإعدادات للافتراضي" يخلص
final ValueNotifier<int> wipeSignal = ValueNotifier<int>(
  0,
); // بيتغير لما "مسح كل حاجة" يخلص
bool homeBusyG = false;
bool machBusyG = false;
bool quickBusyG = false; // الفحص التلقائي الخفيف شغال دلوقتي (الفحص اليدوي بيستنى لحد ما يخلص)

Future<void> waitQuickIdle() async {
  while (quickBusyG) {
    await Future.delayed(const Duration(milliseconds: 400));
  }
}

// v97: الأذونات اللي الفحص التلقائي محتاجها (من غير ما نطلبها): بترجع أسامي الناقص
Future<List<String>> autoPermMissing() async {
  final out = <String>[];
  try {
    if (!(await Permission.manageExternalStorage.status).isGranted) {
      out.add('إذن الوصول لكل الملفات');
    }
  } catch (_) {}
  try {
    if (!(await Permission.notification.status).isGranted) {
      out.add('إذن الإشعارات');
    }
  } catch (_) {}
  return out;
}

// قفل خدمة الخلفية بس لو مفيش فحص تلقائي شغال في أي تاب
Future<void> stopKeepAliveSafe() async {
  if (homeAutoG || machAutoG) return;
  try {
    await _chan.invokeMethod('stopKeepAlive');
  } catch (_) {}
}

// ───────── الفحص التلقائي الخفيف: الملفات اللي اتفحصت (seen) + نتايج النهارده (لكشف التكرار) ─────────
const int _kQuickSeenMax = 800; // آخر 800 مفتاح بس
const int _kQuickBulk = 25; // أكتر من كده في دورة واحدة = مش وصول جديد (فترة/فولدر اتغيّر): ما نفحصهمش تلقائي

String quickKeyOf(File f) {
  var len = 0;
  try {
    len = f.lengthSync();
  } catch (_) {}
  return '${baseName(f.path)}:$len';
}

bool quickHasBaseline() => _readCfg()['quickSeen'] is List;

// v107: الملفات اللي كانت جديدة (مش متشافة) واتقرت في آخر فحص (مفتاح «الاسم:الحجم» → المسار)
Map<String, String> quickNewInRunG = <String, String>{};

// v107: الملفات اللي وصلت مع بعض واتقرت في نفس الفحص التلقائي بس لسه ما كانتش «جاهزة» في دورة المراقبة:
// تتضاف للإشعار لو حجمها ما اتغيرش من أول الفحص لآخره (يعني التنزيل كان خلص فعلاً)
List<MapEntry<String, String>> quickExtraArrivals(
  Map<String, String> newInRun,
  Set<String> readyKeys,
  String Function(String path) currentKey,
) {
  final out = <MapEntry<String, String>>[];
  newInRun.forEach((k, p) {
    if (readyKeys.contains(k)) return;
    if (currentKey(p) == k) out.add(MapEntry(k, p));
  });
  return out;
}

Set<String> loadQuickSeen() {
  final v = _readCfg()['quickSeen'];
  return v is List ? v.map((e) => e.toString()).toSet() : <String>{};
}

void quickMarkSeen(Iterable<String> keys) {
  final cfg = _readCfg();
  final cur = cfg['quickSeen'] is List
      ? (cfg['quickSeen'] as List).map((e) => e.toString()).toList()
      : <String>[];
  final have = cur.toSet();
  for (final k in keys) {
    if (have.add(k)) cur.add(k);
  }
  cfg['quickSeen'] = cur.length > _kQuickSeenMax
      ? cur.sublist(cur.length - _kQuickSeenMax)
      : cur;
  _writeCfg(cfg);
}

// ───────── الفحص الشامل: الباتشات (التقفيل) ثم الملفات (إيصالات الدفع) ورا بعض ─────────
bool chainRunning = false;
bool chainAbort = false;

// بيترمي من جوه حلقات الصفحات/الصور لما تضغط إيقاف، علشان الفحص يقف في ثواني مش بعد ما الملف الكبير يخلص
class ScanStopped implements Exception {
  const ScanStopped();
}

bool homeAutoG = false;
bool machAutoG = false;
final ValueNotifier<int> chainStep = ValueNotifier<int>(
  0,
); // 0 = واقف، 1 = الباتشات، 2 = الملفات
final ValueNotifier<String> chainSummary = ValueNotifier<String>('');
VoidCallback? homeDirChangedG;
VoidCallback? machDirChangedG;
Future<void> Function()? homeRunG;
Future<void> Function()? machRunG;
String Function()? homeSumG;
String Function()? machSumG;

Future<void> runAllScans() async {
  if (chainRunning || homeBusyG || machBusyG) return;
  if (homeRunG == null || machRunG == null) return;
  final perm = await Permission.manageExternalStorage.request();
  if (!perm.isGranted) {
    chainSummary.value = 'لازم تسمح بالوصول لكل الملفات الأول.';
    return;
  }
  chainRunning = true;
  chainAbort = false;
  chainSummary.value = '';
  await waitQuickIdle(); // لو الفحص الخفيف شغال نستناه يخلص
  final chainSw = Stopwatch()..start();
  try {
    await Permission.notification.request();
  } catch (_) {}
  await askBatteryExempt();
  try {
    await _chan.invokeMethod('startKeepAlive', {
      'title': 'A2R POS',
      'text': 'جاري الفحص الشامل (التقفيل + إيصالات الدفع)...',
    });
  } catch (_) {}
  try {
    await _chan.invokeMethod('keepScreenOn', {'on': true});
  } catch (_) {}
  try {
    chainStep.value = 1;
    await homeRunG!();
    if (!chainAbort) {
      chainStep.value = 2;
      await machRunG!();
    }
  } catch (e) {
    _dbg('CHAIN_ERROR $e');
  } finally {
    chainSw.stop();
    final aborted = chainAbort;
    chainRunning = false;
    chainStep.value = 0;
    try {
      if (homeAutoG || machAutoG) {
        await _chan.invokeMethod('startKeepAlive', {
          'title': 'A2R POS',
          'text': 'مراقبة الإيصالات الجديدة...',
        });
      } else {
        await _chan.invokeMethod('stopKeepAlive');
      }
    } catch (_) {}
    try {
      await _chan.invokeMethod('keepScreenOn', {'on': false});
    } catch (_) {}
    final hs = homeSumG?.call() ?? '';
    final ms = machSumG?.call() ?? '';
    chainSummary.value =
        '${aborted ? 'اتوقف الفحص الشامل.' : 'اكتمل الفحص الشامل ✓'}\n'
        '• التقفيل: $hs\n'
        '• إيصالات الدفع: $ms\n'
        '⏱ الوقت المستغرق: ${fmtElapsed(chainSw.elapsed)}';
    try {
      await _chan.invokeMethod('notify', {
        'title': tr('A2R POS - انتهى الفحص الشامل'),
        'text': tr('$hs • $ms • ⏱ ${fmtElapsed(chainSw.elapsed)}'),
      });
    } catch (_) {}
  }
}

// ملخص الفحص الشامل (الأزرار نفسها بقت في الشريط السفلي)
Widget _runAllCard() => ValueListenableBuilder<String>(
  valueListenable: chainSummary,
  builder: (c, sm, _) => sm.isEmpty
      ? const SizedBox.shrink()
      : Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: _statusBox(sm),
        ),
);

// ───────── مبلغ السيستم (صورة A2R Operations Console) + حفظ نتايج فحص التقفيل ─────────
// صورة السيستم: فيها رقم الترمنل + "إجمالي مبالغ السيستم". مش باتش، فمتتعدّش، والمبلغ بيتربط بالباتشات بالترمنل.
class SysTotal {
  String? tid; // رقم الترمنل المقروء (قابل للتعديل من شاشة المراجعة)
  double? amount; // إجمالي مبالغ السيستم (قابل للتعديل)
  final String? date; // بنفس صيغة تاريخ الإيصالات (يوم.شهر)
  final String
  printed; // وقت الطباعة (لو فيه أكتر من صورة لنفس الترمنل ناخد الأحدث)
  final String file;
  int?
  txn; // إيصالات إلكترونية (ده الرقم اللي بنقارن بيه عدد إيصالات الدفع)
  int? txnAll; // إجمالي العمليات
  final String path; // المسار الكامل لصورة السيستم (علشان تتفتح من الكارت)
  List<double> cands; // احتمالات المبالغ المقروءة من الصورة
  bool manual; // اتعدّلت يدوياً؟
  // مش بيتحفظوا: بيتحسبوا من جديد كل مرة من مقارنة المبلغ بالباتشات
  String? review; // سبب "راجع الماكينة" (ترمنل قريب من ماكينة تانية والمبلغ مش مطابق)
  String? tidFixFrom; // الترمنل اللي اتقرا قبل ما يتصحح بالمبلغ (زي 0 اتقرت 1 في آخر رقم)
  String? unitCode; // v96: كود الوحدة بالإنجليزي من الإيصال الجديد (ABIS-1 ...). القديم مفيهوش
  bool tidByAmt = false; // الترمنل مش مقروء واتحدد بالمبلغ (بيتحسب من جديد كل مرة)
  // شريط A2R SYS اللي تطبيق A2R بيحطه تحت صورة السيستم (الترمنل من الوحدة المختارة في A2R)
  String? stripTid;
  String? paperTid; // الترمنل المقروء من الورقة نفسها (قبل الشريط)
  int? manualTotal; // إجمالي العمليات اللي اتكتب يدوي من شاشة التعديل (بيتحفظ مع التصحيح)
  String? reviewedMsg; // نص المراجعة اللي اتأكد عليها بـ ✓ (بيتحفظ مع التصحيح)
  String? srcKey; // v106: مفتاح الصورة الأصلية (اسم:حجم) علشان «دي صورة باتش» من ⋮ الكارت

  SysTotal(
    this.tid,
    this.amount,
    this.date,
    this.printed,
    this.file, {
    this.txn,
    this.txnAll,
    this.path = '',
    List<double>? cands,
    this.manual = false,
    this.unitCode,
    this.stripTid,
    this.paperTid,
  }) : cands = cands ?? <double>[];

  Map<String, dynamic> toJson() => {
    'tid': tid,
    'amt': amount,
    'date': date,
    'pr': printed,
    'f': file,
    'tx': txn,
    'ta': txnAll,
    'p': path,
    'cands': cands,
    'man': manual,
    if (unitCode != null) 'uc': unitCode,
    if (stripTid != null) 'st': stripTid,
    if (paperTid != null) 'pt': paperTid,
    if (srcKey != null) 'sk': srcKey,
  };

  static SysTotal fromJson(Map m) => SysTotal(
    m['tid'] as String?,
    (m['amt'] as num?)?.toDouble(),
    m['date'] as String?,
    (m['pr'] as String?) ?? '',
    (m['f'] as String?) ?? '',
    txn: (m['tx'] as num?)?.toInt(),
    txnAll: (m['ta'] as num?)?.toInt(),
    path: (m['p'] as String?) ?? '',
    cands: ((m['cands'] as List?) ?? const [])
        .map((e) => (e as num).toDouble())
        .toList(),
    manual: m['man'] == true,
    unitCode: m['uc'] as String?,
    stripTid: m['st'] as String?,
    paperTid: m['pt'] as String?,
  )..srcKey = m['sk'] as String?;
}

// حساب مسافة التعديل (تبديل/حذف/إضافة) لمعالجة مؤشر الماوس فوق الرقم
int _editDist(String a, String b) {
  final n = a.length, m = b.length;
  var prev = List<int>.generate(m + 1, (j) => j);
  var cur = List<int>.filled(m + 1, 0);
  for (var i = 1; i <= n; i++) {
    cur[0] = i;
    for (var j = 1; j <= m; j++) {
      final cost = a[i - 1] == b[j - 1] ? 0 : 1;
      cur[j] = math.min(
        math.min(prev[j] + 1, cur[j - 1] + 1),
        prev[j - 1] + cost,
      );
    }
    final tmp = prev;
    prev = cur;
    cur = tmp;
  }
  return prev[m];
}

// مطابقة مرنة لترمنل صورة السيستم (تتجاهل مؤشر الماوس I / T / | / l والمسافات)
String? _findSysTidFuzzy(String text) {
  final dist = <String, int>{};
  final re = RegExp(r'[56S][0O][\d\s/Il|!TJ\[\]\(\)\-_.:]{4,12}\d');
  for (final m in re.allMatches(text)) {
    final raw = m.group(0)!;
    final variants = <String>{
      raw
          .replaceAll(RegExp(r'[Oo]'), '0')
          .replaceAll('S', '5')
          .replaceAll('/', '7')
          .replaceAll(RegExp(r'\D'), ''),
      raw
          .replaceAll(RegExp(r'[Oo]'), '0')
          .replaceAll('S', '5')
          .replaceAll('/', '7')
          .replaceAll(RegExp(r'[Il|!]'), '1')
          .replaceAll(RegExp(r'\D'), ''),
    };
    for (final digits in variants) {
      if (digits.length < 7 || digits.length > 9) continue;
      for (final tid in terminals.keys) {
        final d = _editDist(digits, tid);
        if (d < (dist[tid] ?? 99)) dist[tid] = d;
      }
    }
  }
  if (dist.isEmpty) return null;
  final best = dist.values.reduce(math.min);
  final winners = dist.entries
      .where((e) => e.value == best)
      .map((e) => e.key)
      .toList();
  if (best <= 1 && winners.length == 1) return winners.first;
  return null;
}

// استخراج احتمالات المبالغ في صورة السيستم (مع استبعاد التواريخ زي 19.11.2026)
List<double> _sysCandidateAmounts(String text) {
  // نشيل التواريخ والأوقات الأول علشان 19.11.2026 ما تتقراش 19.11 كمبلغ
  final cleaned = text
      .replaceAll(
        RegExp(r'(?<!\d)\d{1,2}\s?[.\-/]\s?\d{1,2}\s?[.\-/]\s?20\d{2}(?!\d)'),
        ' ',
      )
      .replaceAll(
        RegExp(r'(?<!\d)20\d{2}\s?[.\-/]\s?\d{1,2}\s?[.\-/]\s?\d{1,2}(?!\d)'),
        ' ',
      )
      .replaceAll(RegExp(r'(?<!\d)\d{1,2}:\d{2}(?::\d{2})?(?!\d)'), ' ');

  final out = <double>[];
  void add(double? v) {
    if (v == null || v < 1 || v > 5000000) return;
    final r = round2(v);
    if (!out.any((x) => (x - r).abs() < 0.005)) out.add(r);
  }

  final egpRe = RegExp(
    r'(?<![\d,.])(\d{1,3}(?:[,. ]\d{3})+|\d+)[.,](\d{2})\s*E\s?G\s?[PRF]',
    caseSensitive: false,
  );
  final egpVals = <double>[];
  for (final m in egpRe.allMatches(cleaned)) {
    final v = double.tryParse(
      '${m.group(1)!.replaceAll(RegExp(r'[,. ]'), '')}.${m.group(2)!}',
    );
    if (v != null) egpVals.add(round2(v));
  }
  egpVals.sort((a, b) => b.compareTo(a));
  for (final v in egpVals) {
    add(v);
  }

  final looseRe = RegExp(
    r'(?<![\d,.])(\d{1,3}(?:,\d{3})+|\d{2,})[.,](\d{2})(?![\d.])',
  );
  final looseVals = <double>[];
  for (final m in looseRe.allMatches(cleaned)) {
    final v = double.tryParse(
      '${m.group(1)!.replaceAll(',', '')}.${m.group(2)!}',
    );
    if (v != null) looseVals.add(round2(v));
  }
  looseVals.sort((a, b) => b.compareTo(a));
  for (final v in looseVals) {
    add(v);
  }
  return out.take(5).toList();
}

// أعداد صورة السيستم من مواقع الأسطر (الـ OCR لاتيني فبيقرا الأرقام بس، والعناوين العربي مش مقروءة).
// الترتيب من فوق لتحت بعد سطر التاريخ وقبل سطر المبلغ: إجمالي العمليات، إيصالات إلكترونية، يدوية، ملغية.
// بترجع [إجمالي العمليات، الإلكترونية] أو [null, null] لو مش متأكدين.
List<int?> _sysCounts(RecognizedText rt) {
  final lines = <TextLine>[for (final b in rt.blocks) ...b.lines];
  final egpRe = RegExp(r'\d[.,]\d{2}\s*EG[PR]', caseSensitive: false);
  double? egpTop;
  for (final l in lines) {
    if (egpRe.hasMatch(l.text)) {
      final t = l.boundingBox.top;
      if (egpTop == null || t < egpTop) egpTop = t;
    }
  }
  if (egpTop == null) return [null, null];
  final dateRe = RegExp(r'\d{1,2}\s?[.\-/]\s?\d{1,2}\s?[.\-/]\s?20\d{2}');
  double? dateBottom;
  for (final l in lines) {
    if (dateRe.hasMatch(l.text) && l.boundingBox.top < egpTop) {
      final b = l.boundingBox.bottom;
      if (dateBottom == null || b < dateBottom) dateBottom = b;
    }
  }
  final numRe = RegExp(r'^[^A-Za-z\d]{0,3}(\d{1,5})[^A-Za-z\d]{0,3}$');
  final nums = <MapEntry<double, int>>[];
  for (final l in lines) {
    final m = numRe.firstMatch(l.text.trim());
    if (m == null) continue;
    if (l.boundingBox.bottom > egpTop + 4) continue;
    if (dateBottom != null && l.boundingBox.top < dateBottom - 4) continue;
    nums.add(MapEntry(l.boundingBox.top, int.parse(m.group(1)!)));
  }
  nums.sort((a, b) => a.key.compareTo(b.key));
  if (nums.length < 2) return [null, null];
  final total = nums[0].value, elec = nums[1].value;
  if (elec > total) return [null, null];
  // تأكيد: إجمالي العمليات = الإلكترونية + اليدوية (+ الملغية). لو مش متطابقين يبقى رقم اتقرا غلط
  // (زي 79 تتقرا 19 من صورة الشاشة)، فمش بنعتمد رقم الإلكترونية بدل ما يطلع فرق وهمي.
  if (nums.length >= 3) {
    final manual = nums[2].value;
    final cancelled = nums.length >= 4 ? nums[3].value : null;
    final okSum =
        total == elec + manual ||
        (cancelled != null && total == elec + manual + cancelled);
    if (!okSum) return [total, null];
  }
  return [total, elec];
}

// ── v96slip:begin ── إيصال ملخص الفحص الجديد (A2R Console v96): العناوين عربي + إنجليزي وكود الوحدة بالإنجليزي.
// الإيصالات القديمة (v51 / v60-lite / v94) مفيهاش الكلمات دي، فبتتقرا بالطريقة القديمة زي ما هي من غير أي تغيير.
// كود الوحدة → رقم الماكينة (نفس ترتيب الماكينات في الجدول، والترمنل بيتجاب من numToTid)
const Map<String, int> kUnitCodeOrder = {
  'ABIS-1': 1,
  'ABIS-2': 2,
  'ABIS-3': 3,
  'BORG-1': 4,
  'BORG-2': 5,
  'BORG-3': 6,
  'BORG-4': 7,
  'MONTAZA-1': 8,
  'MONTAZA-2': 9,
  'MONTAZA-3': 10,
  'MOHARRAM-1': 11,
  'MOHARRAM-2': 12,
  'AGAMY-1': 13,
  'AGAMY-2': 14,
  'QABBARY': 15,
  'MKAMEL': 16,
  'AMN': 17,
  'PORT': 18,
  'KHADAMAT': 19,
  'ABIS-S': 20,
  'BORG-S1': 21,
  'BORG-S2': 22,
  'MONTAZA-S': 23,
  'MOHARRAM-S': 24,
  'AGAMY-S': 25,
};

// كود الوحدة من نص الإيصال (متساهل مع غلطات الـ OCR: 0/O ، 1/I/l ، 5/S ، شرطة ناقصة أو مسافة)
String? slipUnitCodeIn(String text) {
  final up = text.toUpperCase();
  final m1 = RegExp(
    r'(?<![A-Z0-9])(AB[I1L|]S|B[O0]RG|M[O0]NTAZA|M[O0]HARRAM|AGAMY)\s?[-–—_.~]?\s?([S5][12]?|[1-4]|[I|L])(?![A-Z0-9])',
  ).firstMatch(up);
  if (m1 != null) {
    final w = m1
        .group(1)!
        .replaceAll('0', 'O')
        .replaceAll(RegExp(r'[1L|]'), 'I');
    var n = m1.group(2)!.replaceAll('5', 'S');
    if (RegExp(r'^[I|L]$').hasMatch(n)) n = '1';
    final code = '$w-$n';
    if (kUnitCodeOrder.containsKey(code)) return code;
  }
  final m2 = RegExp(
    r'(?<![A-Z0-9])(QABBARY|MKAMEL|KHADAMAT|AMN|PORT)(?![A-Z0-9])',
  ).firstMatch(up);
  return m2?.group(1);
}

String? tidOfUnitCode(String? code) {
  final n = code == null ? null : kUnitCodeOrder[code];
  return n == null ? null : numToTid[n];
}

class SlipLabels {
  int? total, card, manual, voids;
  int hits = 0; // عدد العناوين الإنجليزي اللي اتلقت (TOTAL/CARD/MANUAL/VOID)
  // v112: كل الأرقام المرشحة لكل عنوان بالترتيب (الأقوى الأول). العربي اللي جنب العنوان الإنجليزي
  // بيتقري بالقارئ اللاتيني كلام متلخبط وساعات فيه رقم (زي «CARD ‎ul 1Jl»)، فكان بياخد الرقم الغلط
  // ويطلع العدد «متناقض» حتى لو الصورة واضحة. دلوقتي بنجرب المرشحين لحد ما الحساب يتطابق.
  List<List<int>> cands = [<int>[], <int>[], <int>[], <int>[]];
}

// الأعداد بالعناوين الإنجليزي: الرقم في نفس السطر (على الشمال) أو في سطر لوحده جنبه.
SlipLabels slipLabelsOf(List<OcrLine> lines) {
  final out = SlipLabels();
  final labels = <RegExp>[
    // v113: متساهل مع غلطات تصوير الشاشة (T0TAI / CARO / C4RD)
    RegExp(r'(?<![A-Z])T[O0Q]T[A4][L1I|](?![A-Z])'),
    RegExp(r'(?<![A-Z])C[A4][R][D0O](?![A-Z])'),
    RegExp(r'(?<![A-Z])MANU[A4]L(?![A-Z])'),
    RegExp(r'(?<![A-Z])V[O0][I1L|]D(?![A-Z])'),
  ];
  final numRe = RegExp(
    r'(?<![A-Za-z\d.,])(\d{1,3}(?:,\d{3})+|\d{1,5})(?![A-Za-z\d.,])',
  );
  final pureRe = RegExp(r'^[^A-Za-z\d]{0,3}(\d{1,3}(?:,\d{3})+|\d{1,5})[^A-Za-z\d]{0,3}$');
  int? parseN(String g) => int.tryParse(g.replaceAll(',', ''));
  for (var k = 0; k < 4; k++) {
    final c = out.cands[k];
    void add(int? v) {
      if (v != null && !c.contains(v)) c.add(v);
    }

    var found = false;
    for (final l in lines) {
      final up = l.text.toUpperCase();
      // "SYSTEM TOTAL" والمبلغ (EGP) مش من الأعداد
      if (k == 0 && RegExp(r'SYS|STEM|EGP|E\s?G\s?P').hasMatch(up)) continue;
      final lm = labels[k].firstMatch(up);
      if (lm == null) continue;
      if (!found) out.hits++;
      found = true;
      // 1) رقم في نفس السطر قبل العنوان (الإيصال يمين لشمال: الرقم على الشمال من العنوان الإنجليزي)
      final before = up.substring(0, lm.start);
      final after = up.substring(lm.end);
      for (final m in numRe.allMatches(before).toList().reversed) {
        add(parseN(m.group(1)!));
      }
      // 2) الرقم في سطر لوحده على نفس الارتفاع (ML Kit ساعات بيفصلهم) — الأقرب الأول
      final near = <MapEntry<double, int>>[];
      for (final o in lines) {
        if (identical(o, l)) continue;
        final pm = pureRe.firstMatch(o.text.trim());
        if (pm == null) continue;
        final h = math.max(l.h, o.h);
        final dy = (o.cy - l.cy).abs();
        if (dy > h * 0.6) continue;
        final v = parseN(pm.group(1)!);
        if (v != null) near.add(MapEntry(dy, v));
      }
      near.sort((a, b) => a.key.compareTo(b.key));
      for (final e in near) {
        add(e.value);
      }
      // 3) رقم بعد العنوان في نفس السطر (زي «TOTAL 82»، أو كلام عربي متلخبط) — الأضعف
      for (final m in numRe.allMatches(after)) {
        add(parseN(m.group(1)!));
      }
      if (c.isNotEmpty) break; // نفس القديم: أول سطر عنوان فيه رقم
    }
  }
  out
    ..total = out.cands[0].isEmpty ? null : out.cands[0].first
    ..card = out.cands[1].isEmpty ? null : out.cands[1].first
    ..manual = out.cands[2].isEmpty ? null : out.cands[2].first
    ..voids = out.cands[3].isEmpty ? null : out.cands[3].first;
  return out;
}

// [إجمالي العمليات، الإلكترونية] من العناوين، بنفس قاعدة التأكيد القديمة (الإجمالي = إلكترونية + يدوية (+ ملغية)).
// null = مفيش أعداد مقروءة بالعناوين (نرجع للطريقة القديمة).
List<int?>? slipCountsByLabels(SlipLabels lab) {
  final t = lab.total, c = lab.card;
  if (t == null) return null;
  // v100: صف MANUAL/VOID بيتطبع بس لو أكبر من صفر، فالغايب = صفر مش «مش مقروء».
  // الإجمالي = إلكترونية + يدوية، والملغي ممكن يتضاف أو لأ (قاعدة التأكيد القديمة).
  bool ok(int t, int c, int m, int v) => c <= t && (t == c + m || t == c + m + v);
  if (c != null && ok(t, c, lab.manual ?? 0, lab.voids ?? 0)) return [t, c];
  // v112: القراءة الأولى متناقضة: نجرب باقي الأرقام المرشحة لكل عنوان (بالترتيب) لحد ما الحساب يتطابق.
  // لازم الإجمالي والإلكترونية الاتنين مقروين جنب عناوينهم — مفيش أي رقم بيتألف.
  // الأقرب للقراءة الأولى يكسب (أقل مجموع ترتيب للمرشحين).
  List<int> opt(List<int> l) => l.isEmpty ? const [0] : l;
  final ts = lab.cands[0], cs = lab.cands[1], ms = opt(lab.cands[2]), vs = opt(lab.cands[3]);
  List<int>? best;
  var bestScore = 1 << 30;
  for (var i = 0; i < ts.length; i++) {
    for (var j = 0; j < cs.length; j++) {
      for (var a = 0; a < ms.length; a++) {
        for (var b = 0; b < vs.length; b++) {
          final sc = i + j + a + b;
          if (sc < bestScore && ok(ts[i], cs[j], ms[a], vs[b])) {
            bestScore = sc;
            best = [ts[i], cs[j]];
          }
        }
      }
    }
  }
  if (best != null) return best;
  return [t, null];
}

// v113: أعداد إيصال A2R SYSTEM بالترتيب (من غير عناوين): الصفوف بين التاريخ/العنوان و«SYSTEM TOTAL».
// القيمة مطبوعة على الشمال في كل صف. لازم الحساب يتطابق، غير كده null (مفيش رقم بيتألف).
List<int?>? slipCountsByRows(List<OcrLine> lines) {
  if (lines.isEmpty) return null;
  final sysLab = RegExp(r'SYS\s*T[E3]M\s*T[O0]TAL|STEM\s*T[O0]TAL|\d[.,]\d{2}\s*E\s?G\s?[PRF]');
  double? bottomY;
  for (final l in lines) {
    if (sysLab.hasMatch(l.text.toUpperCase())) {
      if (bottomY == null || l.top < bottomY) bottomY = l.top;
    }
  }
  if (bottomY == null) return null;
  final dateRe = RegExp(r'\d{1,2}\s?[.\-/]\s?\d{1,2}\s?[.\-/]\s?20\d{2}');
  final titleRe = RegExp(r'A2R\s*SYS\s*T[E3]M|OPERAT|CONSOL');
  double? topY;
  for (final l in lines) {
    if (l.top >= bottomY) continue;
    final up = l.text.toUpperCase();
    // شريط A2R SYS تحت الصورة مش جوه الإيصال
    if (RegExp(r'A2R\s*SYS\s+\d').hasMatch(up)) continue;
    if (dateRe.hasMatch(l.text) || titleRe.hasMatch(up)) {
      if (topY == null || l.bottom > topY) topY = l.bottom;
    }
  }
  if (topY == null) return null;
  final tokRe = RegExp(r'(?<![A-Za-z\d.,:/%])([\dOIl|]{1,5}(?:,\d{3})?)(?![A-Za-z\d.,:/%])');
  final cand = <OcrLine>[];
  for (final l in lines) {
    if (l.cy <= topY || l.cy >= bottomY) continue;
    cand.add(l);
  }
  cand.sort((a, b) => a.cy.compareTo(b.cy));
  // صفوف: سطور على نفس الارتفاع = صف واحد، القيمة = أشمل رقم في الصف
  final rows = <List<OcrLine>>[];
  for (final l in cand) {
    if (rows.isNotEmpty) {
      final r0 = rows.last.first;
      if ((l.cy - r0.cy).abs() <= math.max(l.h, r0.h) * 0.6) {
        rows.last.add(l);
        continue;
      }
    }
    rows.add([l]);
  }
  final vals = <int>[];
  for (final r in rows) {
    int? best;
    double bestX = 1e9;
    for (final l in r) {
      for (final m in tokRe.allMatches(l.text)) {
        final g = m.group(1)!;
        if (!RegExp(r'\d').hasMatch(g)) continue;
        final d = g
            .replaceAll(',', '')
            .replaceAll('O', '0')
            .replaceAll(RegExp(r'[Il|]'), '1');
        final v = int.tryParse(d);
        if (v == null) continue;
        // مكان الرقم تقريبياً في السطر (الأشمل = القيمة)
        final x = l.left + (l.right - l.left) * (m.start / math.max(1, l.text.length));
        if (x < bestX) {
          bestX = x;
          best = v;
        }
      }
    }
    if (best != null) vals.add(best);
  }
  if (vals.length < 2 || vals.length > 4) return null;
  final t = vals[0], c = vals[1];
  if (c > t) return null;
  final rest = vals.sublist(2);
  final ok = rest.isEmpty
      ? t == c
      : (rest.length == 1
          ? (t == c + rest[0] || t == c)
          : (t == c + rest[0] || t == c + rest[0] + rest[1]));
  if (!ok) return null;
  return [t, c];
}

// v114: سطر الكود في إيصال الكونسول v117 تحت الإجمالي (خط ثابت):
// «A2R <TID أو -> T<الإجمالي> C<الإلكترونية> M<اليدوية> V<الملغية> <المبلغ>».
// بيتقري الأول. لازم الإجمالي = إلكترونية + يدوية (+ ملغية)، غير كده بنتجاهله ونرجع للقراءة العادية.
// الإيصالات الأقدم (v116 ومن غير سطر الكود، و v51–v96) مالهاش السطر ده فبتتقري زي الأول بالظبط.
class SysCodeLine {
  final String? tid;
  final int total, card, manual, voids;
  final double amount;
  const SysCodeLine(this.tid, this.total, this.card, this.manual, this.voids, this.amount);
}

String _codeDigits(String s) => s
    .replaceAll(RegExp(r'\s'), '')
    .replaceAll(RegExp('[OQD]'), '0')
    .replaceAll(RegExp(r'[IL|!]'), '1')
    .replaceAll('S', '5')
    .replaceAll('B', '8')
    .replaceAll('Z', '2');

SysCodeLine? sysCodeLineIn(String text) {
  final up = text.toUpperCase();
  const d = r'[0-9OQDIL|!SBZ]';
  final re = RegExp(
    'A\\s?[2Z]\\s?R\\s{0,3}(5\\s?[0OQD](?:\\s?$d){6}|[-–—_~])\\s{0,3}'
    'T\\s?($d{1,5})\\s{0,3}[C(]\\s?($d{1,5})\\s{0,3}[MN]\\s?($d{1,5})\\s{0,3}[VY]\\s?($d{1,5})\\s{1,3}'
    '($d{1,7}\\s?[.,]\\s?$d{2})(?![0-9])',
  );
  for (final m in re.allMatches(up)) {
    final t = int.tryParse(_codeDigits(m.group(2)!));
    final c = int.tryParse(_codeDigits(m.group(3)!));
    final mn = int.tryParse(_codeDigits(m.group(4)!));
    final v = int.tryParse(_codeDigits(m.group(5)!));
    final a = double.tryParse(_codeDigits(m.group(6)!).replaceAll(',', '.'));
    if (t == null || c == null || mn == null || v == null || a == null) continue;
    if (c > t || !(t == c + mn || t == c + mn + v)) continue; // نفس قاعدة التأكيد
    if (a < 0 || a > 10000000) continue;
    String? tid = _codeDigits(m.group(1)!);
    if (!RegExp(r'^50\d{6}$').hasMatch(tid)) tid = null;
    return SysCodeLine(tid, t, c, mn, v, round2(a));
  }
  return null;
}

List<OcrLine> _linesFromText(String text) {
  final out = <OcrLine>[];
  var i = 0;
  for (final t in text.split('\n')) {
    final tt = t.trim();
    if (tt.isEmpty) continue;
    out.add(OcrLine(tt, 0, 100, i * 20.0, i * 20.0 + 14));
    i++;
  }
  return out;
}
// ── v96slip:end ──

// v109: مبلغ من كلمة OCR متلخبطة (24,049.95 / 24.049,95 / 24 049.95 / 24,O49.9S EGP)
double? sysMoneyTok(String raw) {
  final s = raw
      .toUpperCase()
      .replaceAll(RegExp(r'SYS\w*|T[O0]TAL|E\s?[G6C]\s?[PRF]'), ' ');
  final ms = RegExp(r'[0-9OQDIL|SB][0-9OQDIL|SB ,.]{2,}[0-9OQDIL|SB]')
      .allMatches(s)
      .map((m) => m.group(0)!)
      .toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final m in ms) {
    final t = m
        .replaceAll(RegExp('[OQD]'), '0')
        .replaceAll(RegExp(r'[IL|]'), '1')
        .replaceAll('S', '5')
        .replaceAll('B', '8')
        .replaceAll(' ', '');
    final mm = RegExp(r'^(\d{1,3}(?:[,.]\d{3})+|\d{1,7})[.,](\d{2})$').firstMatch(t);
    if (mm == null) continue;
    final v = double.tryParse(
      '${mm.group(1)!.replaceAll(RegExp('[,.]'), '')}.${mm.group(2)!}',
    );
    if (v != null && v >= 1 && v <= 5000000) return round2(v);
  }
  return null;
}

// v109: المبلغ اللي جنب «SYSTEM TOTAL» (إيصال ملخص A2R SYSTEM): في نفس السطر أو سطر لوحده على نفس الارتفاع
double? sysTotalByLabel(List<OcrLine> lines) {
  final lab = RegExp(r'SYS\s*T[E3]M|[S5]Y[S5]T|STEM\s*T[O0]TAL');
  for (final l in lines) {
    if (!lab.hasMatch(l.text.toUpperCase())) continue;
    final own = sysMoneyTok(l.text);
    if (own != null) return own;
    double best = 1e9;
    double? val;
    for (final o in lines) {
      if (identical(o, l)) continue;
      final h = math.max(l.h, o.h);
      final dy = (o.cy - l.cy).abs();
      if (dy > h * 1.5) continue;
      final v = sysMoneyTok(o.text);
      if (v == null) continue;
      if (dy < best) {
        best = dy;
        val = v;
      }
    }
    if (val != null) return val;
  }
  return null;
}

// v106: علامات إيصال ملخص الفحص بتاع الكونسول الجديد (A2R SYSTEM) بالإنجليزي (قارئ ML Kit لاتيني بس)
bool isA2rSystemSlipText(String text) {
  final up = text.toUpperCase();
  return RegExp(
    r'A2R\s*SYS\s*T[E3]M|SYS\s*T[E3]M\s*T[O0]TAL',
  ).hasMatch(up);
}

// v106: «دي صورة سيستم» / «دي صورة باتش» من ⋮ الكارت (بيتحفظ للمرة الجاية في .app_fix.json)
String? kindOverrideOf(Map<String, dynamic> fixes, String key) {
  final v = fixes['kind:$key'];
  return v == 'sys' || v == 'batch' ? v as String : null;
}

void saveKindOverride(String key, String kind) {
  if (key.isEmpty) return;
  try {
    final m = loadFixes();
    m['kind:$key'] = kind;
    writeJsonSafe(fixPath, m);
  } catch (_) {}
}

// مفتاح الصورة الأصلية لصورة سيستم (اسم:حجم) زي مفتاح الفحص
String? sysSourceKey(SysTotal s) {
  if (s.srcKey != null && s.srcKey!.isNotEmpty) return s.srcKey;
  try {
    if (s.path.isNotEmpty && File(s.path).existsSync()) {
      return '${baseName(s.path)}:${File(s.path).lengthSync()}';
    }
  } catch (_) {}
  return null;
}

// ── sysstrip:begin ── شريط A2R SYS تحت صورة السيستم (تطبيق A2R بيكتبه من الوحدة المختارة):
//   A2R SYS 50383702 MKAMEL 23.11.2026
// الصور القديمة مفيهاش الشريط فبتتقرا بالطريقة القديمة زي ما هي.
class SysStrip {
  final String? tid; // الترمنل بعد التأكيد بالكود (null لو مش مقروء أو الرقم والكود مختلفين جامد)
  final String? rawTid;
  final String? code;
  final Set<int> lines; // أرقام سطور الشريط في النص (بتتشال قبل قراءة الورقة)
  SysStrip(this.tid, this.rawTid, this.code, this.lines);
}

final RegExp _stripMarkRe = RegExp(r'(?<![A-Z0-9])[A4][2Z]\s?R\s*[S5]\s?Y\s?[S5](?![A-Z])');

String _stripDigits(String t) => t
    .toUpperCase()
    .replaceAll(RegExp('[OQD]'), '0')
    .replaceAll(RegExp(r'[IL|!]'), '1')
    .replaceAll('S', '5')
    .replaceAll('B', '8')
    .replaceAll('Z', '2');

SysStrip? sysStripIn(String text) {
  final ls = text.split('\n');
  for (var i = 0; i < ls.length; i++) {
    final up = ls[i].toUpperCase();
    final m = _stripMarkRe.firstMatch(up);
    if (m == null) continue;
    final used = <int>{i};
    var rest = up.substring(m.end).trim();
    // ML Kit ممكن يقسم الشريط سطرين: "A2R SYS" لوحده والباقي في السطر اللي بعده
    if (!RegExp(r'\d').hasMatch(rest) && i + 1 < ls.length) {
      rest = ls[i + 1].toUpperCase().trim();
      used.add(i + 1);
    }
    final toks = rest.split(RegExp(r'\s+')).where((t) => t.isNotEmpty).toList();
    String? raw;
    for (var k = 0; k < toks.length && k < 3 && raw == null; k++) {
      for (final cand in [
        toks[k],
        if (k + 1 < toks.length) toks[k] + toks[k + 1],
      ]) {
        final d = _stripDigits(cand).replaceAll(RegExp(r'[^0-9]'), '');
        if (RegExp(r'^50\d{6}$').hasMatch(d) && _stripDigits(cand).replaceAll(RegExp(r'[^0-9A-Z]'), '').length == 8) {
          raw = d;
          break;
        }
      }
    }
    final code = slipUnitCodeIn(rest);
    final codeTid = tidOfUnitCode(code);
    final rawOk = raw != null && terminals.containsKey(raw);
    String? tid;
    if (rawOk && (codeTid == null || codeTid == raw)) {
      tid = raw;
    } else if (rawOk && codeTid != null) {
      // رقم واحد فرق = الرقم اتقرا غلط والكود (حروف) أثبت. أكتر من كده = مش متأكدين
      tid = _tidDigitDist(raw, codeTid) <= 1 ? codeTid : null;
    } else {
      tid = codeTid;
    }
    return SysStrip(tid, raw, code, used);
  }
  return null;
}

String _tidName(String t) {
  final info = terminals[t];
  return info == null ? t : '${machineLabel(info.orderNum)} ($t)';
}
// ── sysstrip:end ──

SysTotal? parseSysConsole(
  String text,
  String file, {
  RecognizedText? rt,
  String path = '',
  bool force = false, // v106: «دي صورة سيستم» من ⋮ الكارت = اقراها سيستم من غير شروط الكشف
}) {
  // الشريط بيتقرا لوحده وبيتشال من النص، علشان قراءة الورقة نفسها تفضل زي ما هي
  final strip = sysStripIn(text);
  if (strip != null) {
    final ls = text.split('\n');
    text = [
      for (var i = 0; i < ls.length; i++)
        if (!strip.lines.contains(i)) ls[i],
    ].join('\n');
  }
  // v114: سطر الكود (إيصال الكونسول v117) — لو موجود ومتطابق هو الأساس
  final code = sysCodeLineIn(text);
  final up = text.toUpperCase();
  final hasTitle = RegExp(r'OPERATIONS?\s*CONS|A2R\s*OPER').hasMatch(up);
  final printedM = RegExp(
    r'PRINTED\W{0,3}\s*(20\d{2})\s*[-/.]\s*(\d{1,2})\s*[-/.]\s*(\d{1,2})(?:\s+(\d{1,2}:\d{2}(?::\d{2})?))?',
    caseSensitive: false,
  ).firstMatch(text);
  final egpRe = RegExp(
    r'(?<![\d,.])(\d{1,3}(?:[,. ]\d{3})+|\d+)[.,](\d{2})\s*E\s?G\s?[PRF]',
    caseSensitive: false,
  );
  double? amount;
  for (final m in egpRe.allMatches(text)) {
    final v = double.tryParse(
      '${m.group(1)!.replaceAll(RegExp(r'[,. ]'), '')}.${m.group(2)!}',
    );
    if (v != null && (amount == null || v > amount)) amount = round2(v);
  }

  // الصورة متصورة من بعيد / بزاوية: العنوان و Printed غالباً بيتقروا غلط أو بيتقصوا. فنعتمد على علامات تانية كتير
  // (أجزاء من العنوان، v60-lite، اسم المستخدم، Printed) ونكتفي بواحدة قوية + حاجة معاها.
  final titleish = RegExp(r'A2R|OPERAT|ERATIONS|CONSOL|ONSOL|NSOLE')
      .hasMatch(up);
  final liteish = RegExp(
    r'V\s?\d{2}\s?[-–]\s?\W?\s?[LI1!|]\s?[I1!|]?\s?TE|\bLITE\b',
  ).hasMatch(up);
  final userish = RegExp(r'AHMED\s*RAMADAN|AHMED\s*RAM').hasMatch(up);
  final printedish = printedM != null || up.contains('PRINTED');
  final extra = [
    liteish,
    userish,
    printedish,
    amount != null,
  ].where((b) => b).length;
  // v96: العناوين الإنجليزي (TOTAL/CARD/MANUAL/VOID) موجودة بس في الإيصال الجديد
  final slipLines = rt != null ? toLines(rt) : _linesFromText(text);
  final lab = slipLabelsOf(slipLines);
  // v113: إيصال A2R SYSTEM (الكونسول الجديد v116) متصور من الشاشة: كفاية عنوان واحد مقروء
  final a2rSys = isA2rSystemSlipText(text);
  final newSlip = lab.hits >= 2 || (a2rSys && lab.hits >= 1);
  // v106: إيصال ملخص الكونسول الجديد (A2R SYSTEM): «A2R SYSTEM» / «SYSTEM TOTAL» أو العناوين الإنجليزي
  // مع كود الوحدة (AGAMY-2 ...). إيصال الباتش الحقيقي فيه BATCH CLOSED فمبيتلخبطش.
  final sysSlip = !_hasBatchClosedText(text) &&
      (isA2rSystemSlipText(text) ||
          (newSlip && slipUnitCodeIn(text) != null));
  final strong =
      code != null ||
      sysSlip ||
      hasTitle ||
      (titleish && extra >= 1) ||
      extra >= 3 ||
      (newSlip && lab.hits >= 3 && amount != null) ||
      (strip?.tid != null && amount != null);

  String? tid = findTerminalIn([text]);
  tid ??= RegExp(r'(?<!\d)(50\d{6})(?!\d)').firstMatch(text)?.group(1);
  // أرقام الترمنل المقروءة بمسافات أو O بدل 0 (تصوير من بعيد)
  if (tid == null) {
    final sp = RegExp(r'(?<!\d)5[0O](?:\s?\d){6}(?!\d)')
        .firstMatch(text)
        ?.group(0);
    if (sp != null) {
      final d = sp.replaceAll(RegExp(r'\s'), '').replaceAll('O', '0');
      if (RegExp(r'^50\d{6}$').hasMatch(d)) tid = d;
    }
  }
  // قراءة غلط في رقم أو اتنين: أقرب ترمنل معروف (بشرط يكون واحد بس)
  tid ??= findTerminalFuzzyIn([text], null);
  tid ??= _findSysTidFuzzy(text);
  // v114: الترمنل المطبوع في سطر الكود أدق من قراءة الرقم الكبير
  if (code?.tid != null) tid = code!.tid;
  final paperTid = tid;
  final stripTid = strip?.tid;
  // الشريط هو الأساس: لو الورقة مش مقروءة أو فرقها رقم واحد بس (غلطة قراءة) ناخد ترمنل الشريط.
  // لو الورقة بتقول ماكينة مختلفة خالص، التأكيد بالمبلغ بيحصل في reconcileSysTids.
  if (stripTid != null &&
      (tid == null || tid == stripTid || _tidDigitDist(tid, stripTid) <= 1)) {
    tid = stripTid;
  }
  final cands = _sysCandidateAmounts(text);
  // v109: إيصال A2R SYSTEM: المبلغ اللي جنب «SYSTEM TOTAL» حتى لو EGP أو الأرقام اتقرت غلط
  final byLabel = sysTotalByLabel(slipLines);
  if (byLabel != null) {
    cands.removeWhere((x) => (x - byLabel).abs() < 0.005);
    cands.insert(0, byLabel);
    amount ??= byLabel;
  }
  amount ??= cands.isNotEmpty ? cands.first : null;
  if (code != null) {
    // v114: مبلغ سطر الكود. لو المبلغ الكبير اتقري ومختلف، بيفضل هو والكود يتضاف كمرشح (المراجعة زي ما هي).
    if (!cands.any((x) => (x - code.amount).abs() < 0.005)) {
      cands.insert(amount == null ? 0 : math.min(1, cands.length), code.amount);
    }
    amount ??= code.amount;
    _dbg('SYS_CODE $file tid=${code.tid} T${code.total} C${code.card} M${code.manual} V${code.voids} '
        'amt=${code.amount} read=$amount');
  }

  if (force) {
    // v106: اختيار يدوي، مفيش رفض
  } else if (!strong) {
    // مفيش علامات كفاية: نتأكد من علامات تانية (Printed + EGP + ترمنل معروف) ومن إنه مش إيصال بنك
    // أو: (تاريخ يوم.شهر.سنة + مبلغ EGP + ترمنل معروف) من غير أي كلمة من إيصال بنك (صور الشاشة اللي العنوان فيها مش مقروء)
    final hasDmy = RegExp(
      r'(?<!\d)\d{1,2}\s?[.\-/]\s?\d{1,2}\s?[.\-/]\s?20\d{2}(?!\d)',
    ).hasMatch(text);
    final lenient =
        amount != null &&
        hasDmy &&
        findTerminalIn([text]) != null &&
        classifyReceipt(text) == 'other';
    if (!lenient) {
      if (printedM == null || amount == null) return null;
      if (classifyReceipt(text) != 'other') return null;
      if (findTerminalIn([text]) == null) return null;
    }
  } else if (classifyReceipt(text) == 'batch' && !hasTitle && !titleish) {
    return null; // إيصال بنك حقيقي، مش سيستم
  }
  // صورة سيستم قوية بس الترمنل مش مقروء: برضه مش باتش (بتتسجل بترمنل فاضي وبيطلع تحذير)
  if (tid == null && !strong && !force) return null;

  String? date;
  final dm = RegExp(
    r'(?<!\d)(\d{1,2})\s?[.\-/]\s?(\d{1,2})\s?[.\-/]\s?(20\d{2})(?!\d)',
  ).firstMatch(text);
  if (dm != null) {
    date = '${int.parse(dm.group(1)!)}.${int.parse(dm.group(2)!)}';
  } else if (printedM != null) {
    date = '${int.parse(printedM.group(3)!)}.${int.parse(printedM.group(2)!)}';
  }
  var printed = '';
  if (printedM != null) {
    final t = printedM.group(4);
    final tt = t == null
        ? ''
        : t.split(':').map((e) => e.padLeft(2, '0')).join(':');
    printed =
        '${printedM.group(1)}-${printedM.group(2)!.padLeft(2, '0')}-${printedM.group(3)!.padLeft(2, '0')} $tt';
  }
  var cnt = rt == null ? <int?>[null, null] : _sysCounts(rt);
  String? unitCode;
  if (newSlip) {
    final byLab = slipCountsByLabels(lab);
    if (byLab != null) cnt = byLab;
    unitCode = slipUnitCodeIn(text);
  }
  // v113: إيصال الكونسول الجديد (A2R SYSTEM / عناوين إنجليزي) والعناوين مش مقروءة كفاية:
  // الأرقام بالترتيب تحت التاريخ وفوق SYSTEM TOTAL (TOTAL ثم CARD ثم MANUAL/VOID لو موجودين).
  // الصف اللي مش مطبوع = صفر (الكونسول من v100 بيطبع MANUAL/VOID بس لو أكبر من صفر).
  if (cnt[1] == null && (a2rSys || newSlip)) {
    final byRows = slipCountsByRows(slipLines);
    if (byRows != null) cnt = byRows;
  }
  // v114: سطر الكود متطابق = الأعداد منه (الأدق). المكتوب بإيدك بيغلب بعدين زي الأول.
  if (code != null) {
    cnt = [code.total, code.card];
    unitCode ??= slipUnitCodeIn(text);
  }
  return SysTotal(
    tid,
    amount,
    date,
    printed,
    file,
    txnAll: cnt[0],
    txn: cnt[1],
    path: path,
    cands: cands,
    unitCode: unitCode,
    stripTid: stripTid,
    paperTid: stripTid != null ? paperTid : null,
  );
}

// v114b: صورة سيستم مش مقروءة (من غير ترمنل/كود وحدة أو مبلغ شكله تاريخ) كانت بتتقرا تاني في كل فحص
// (صورة شاشة مش واضحة أخدت ~107 ثانية كل مرة وأخّرت إشعار «تمام»). دلوقتي بتتقرا تاني مرة واحدة بس
// بعد التحديث (علامة v114r)، وبعدين بتتاخد من الكاش. «إعادة قراءة» اليدوي أو تغيير الصورة بيقراها تاني.
bool consoleCacheRetry(Map ce, bool amtLooksDate) {
  if (ce['v114r'] == true) return false;
  return (ce['tid'] == null && ce['uc'] == null) ||
      ce['cands'] == null ||
      amtLooksDate;
}

// v114b: سقف وقت للقراءة المعززة (إزالة التموجات + قراءة تالتة) لصورة سيستم واحدة. بعد السقف بنكمّل باللي اتقرا.
const Duration kSysExtraReadCap = Duration(seconds: 15);
Future<T?> capWait<T>(Future<T> f, Duration left) async {
  if (left <= Duration.zero) return null;
  try {
    return await f.timeout(left);
  } on TimeoutException {
    return null;
  }
}

// قراءة تانية معززة لصورة السيستم، بس لو القراءة الأولى ناقصها الترمنل أو المبلغ.
// الصورة الكويسة متتكلفش حاجة (مفيش OCR إضافي)، والناقصة بتاخد قراءة محسّنة تكمّل الحقول الفاضية بس.
Future<SysTotal> _sysSecondRead(
  SysTotal base,
  String imgPath,
  String enhPath,
  TextRecognizer rec,
) async {
  if (base.tid != null && base.amount != null) return base;
  final capSw = Stopwatch()..start();
  // v114b: اسم مختلف كل مرة: لو السقف عدّى والتحسين لسه شغال في الخلفية ما يكتبش على صورة تانية
  enhPath = enhPath.replaceAll(
    '.jpg',
    '_${DateTime.now().microsecondsSinceEpoch}.jpg',
  );
  try {
    final res2 = await capWait(
      () async {
        await enhanceImageAsync(imgPath, enhPath);
        return rec.processImage(InputImage.fromFilePath(enhPath));
      }(),
      kSysExtraReadCap - capSw.elapsed,
    );
    if (res2 == null) {
      _dbg('SYS_READ2_CAP ${base.file} ${capSw.elapsedMilliseconds}ms');
      return base;
    }
    try {
      File(enhPath).deleteSync();
    } catch (_) {}
    var sp2 = parseSysConsole(
      res2.text,
      base.file,
      rt: res2,
      path: base.path,
    );
    // v109: لسه المبلغ مش مقروء (صورة شاشة بتموجات): قراءة تالتة بعد إزالة التموجات — بس للصورة الناقصة
    if (base.amount == null && sp2?.amount == null) {
      try {
        // v114b: اسم مختلف كل مرة (لو اتعدّى السقف والتحويل لسه شغال في الخلفية ما يكتبش على صورة تانية)
        final dmPath = enhPath.replaceAll(
          '.jpg',
          '_dm${DateTime.now().microsecondsSinceEpoch}.jpg',
        );
        final res3 = await capWait(
          () async {
            await demoireImageAsync(imgPath, dmPath);
            return rec.processImage(InputImage.fromFilePath(dmPath));
          }(),
          kSysExtraReadCap - capSw.elapsed,
        );
        if (res3 == null) {
          _dbg('SYS_DEMOIRE_CAP ${base.file} ${capSw.elapsedMilliseconds}ms');
          throw TimeoutException('cap');
        }
        try {
          File(dmPath).deleteSync();
        } catch (_) {}
        final sp3 = parseSysConsole(
          res3.text,
          base.file,
          rt: res3,
          path: base.path,
          force: true,
        );
        _dbg('SYS_DEMOIRE ${base.file} amt=${sp3?.amount} txn=${sp3?.txnAll}/${sp3?.txn}');
        if (sp3 != null && (sp3.amount != null || sp2 == null)) {
          if (sp2 != null) {
            for (final c in sp2.cands) {
              if (!sp3.cands.any((x) => (x - c).abs() < 0.005)) sp3.cands.add(c);
            }
            sp3.tid ??= sp2.tid;
            sp3.txn ??= sp2.txn;
            sp3.txnAll ??= sp2.txnAll;
          }
          sp2 = sp3;
        }
      } catch (_) {}
    }
    if (sp2 == null) return base;
    final mergedCands = List<double>.from(base.cands);
    for (final c in sp2.cands) {
      if (!mergedCands.any((x) => (x - c).abs() < 0.005)) mergedCands.add(c);
    }
    return SysTotal(
      base.tid ?? sp2.tid,
      base.amount ?? sp2.amount,
      base.date ?? sp2.date,
      base.printed.isNotEmpty ? base.printed : sp2.printed,
      base.file,
      txn: base.txn ?? sp2.txn,
      txnAll: base.txnAll ?? sp2.txnAll,
      path: base.path.isNotEmpty ? base.path : sp2.path,
      cands: mergedCands,
      manual: base.manual,
      unitCode: base.unitCode ?? sp2.unitCode,
      stripTid: base.stripTid ?? sp2.stripTid,
      paperTid: base.paperTid ?? sp2.paperTid,
    );
  } catch (_) {
    return base;
  }
}

String _fmtMoney(double v) {
  final s = v.toStringAsFixed(2);
  final p = s.split('.');
  final neg = p[0].startsWith('-');
  final digits = neg ? p[0].substring(1) : p[0];
  final b = StringBuffer();
  for (var i = 0; i < digits.length; i++) {
    if (i > 0 && (digits.length - i) % 3 == 0) b.write(',');
    b.write(digits[i]);
  }
  return '${neg ? '-' : ''}$b.${p[1]}';
}

// نتايج قراءة كل صورة (بتتحفظ في SharedPreferences: بتتمسح مع "مسح البيانات والكاش").
// الفحص الجديد بيقرا بس الصور الجديدة، والباقي بيتاخد من هنا.
const int _kScanVer = 2;
const String _kScanCacheKey = 'closing_scan_cache_v1';
Map<String, dynamic> _scanCache = <String, dynamic>{};
bool _scanCacheLoaded = false;
int _scanCacheDirty = 0;

Future<void> loadScanCache() async {
  if (_scanCacheLoaded) return;
  try {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_kScanCacheKey);
    _scanCache = raw == null
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(jsonDecode(raw) as Map);
  } catch (_) {
    _scanCache = <String, dynamic>{};
  }
  // نشيل اللي أقدم من 21 يوم علشان الحجم ما يكبرش
  final limit = DateTime.now()
      .subtract(const Duration(days: 21))
      .millisecondsSinceEpoch;
  _scanCache.removeWhere(
    (k, v) => v is! Map || ((v['ts'] as num?) ?? 0) < limit,
  );
  _scanCacheLoaded = true;
}

Future<void> saveScanCache() async {
  try {
    final p = await SharedPreferences.getInstance();
    await p.setString(_kScanCacheKey, jsonEncode(_scanCache));
    _scanCacheDirty = 0;
  } catch (_) {}
}

Future<void> clearScanCache() async {
  _scanCache = <String, dynamic>{};
  _scanCacheLoaded = true;
  _scanCacheDirty = 0;
  try {
    final p = await SharedPreferences.getInstance();
    await p.remove(_kScanCacheKey);
  } catch (_) {}
}

void _cachePut(String key, Map<String, dynamic> e) {
  e['v'] = _kScanVer;
  e['ts'] = DateTime.now().millisecondsSinceEpoch;
  _scanCache[key] = e;
  _scanCacheDirty++;
}

Map<String, dynamic> _receiptToCache(ReceiptItem it, int? rot) => {
  'k': 'receipt',
  'tid': it.tid,
  'row': it.row,
  'unit': it.unitName,
  'amt': it.amount,
  'date': it.date,
  'ok': it.ok,
  'how': it.how,
  'bat': it.batches,
  'alt': it.alt,
  'rep': it.reprintSummary,
  'nobc': it.missingBatchClosed,
  'txn': it.txn,
  'cands': it.cands,
  'rot': rot,
  if (it.multiNote != null) 'mn': it.multiNote,
  if (it.nearNote != null) 'nn': it.nearNote,
  'v101': true, // v101: اتقرت بعد إصلاح الإيصالات اللازقة في بعض
  'v106': true, // v106: اتقرت بعد كشف إيصال ملخص A2R SYSTEM
};

// v101: قراءة محفوظة قبل إصلاح الإيصالات اللازقة، ومبلغها مش مؤكد أو صورتها فيها كذا باتش
// = تتقرا تاني مرة واحدة (أي صورة تانية بتتاخد من الكاش زي ما هي، فمفيش بطء)
bool _cacheNeedsV101(Map c) =>
    c['k'] == 'receipt' && c['v101'] != true && (c['ok'] != true || c['mn'] != null);

ReceiptItem _receiptFromCache(Map<String, dynamic> c, String key, String path) {
  final tid0 = c['tid'] as String?;
  final tid = tid0 != null && terminals.containsKey(tid0)
      ? tid0
      : null; // v102: ماكينة اتمسحت بعد الفحص
  final item = ReceiptItem(
    path: path,
    tid: tid,
    orderNum: tid != null ? terminals[tid]!.orderNum : null,
    row: c['row'] as int?,
    unitName: c['unit'] as String?,
    amount: ((c['amt'] as num?) ?? 0).toDouble(),
    date: c['date'] as String?,
    key: key,
    ok: c['ok'] == true,
    how: (c['how'] as String?) ?? 'none',
    batches: ((c['bat'] as List?) ?? const [])
        .map((e) => (e as num).toDouble())
        .toList(),
    alt: (c['alt'] as num?)?.toDouble(),
    reprintSummary: c['rep'] == true,
    missingBatchClosed: c['nobc'] == true,
  );
  item.txn = c['txn'] as int?;
  item.cands = ((c['cands'] as List?) ?? const [])
      .map((e) => (e as num).toDouble())
      .toList();
  item.multiNote = c['mn'] as String?;
  item.nearNote = c['nn'] as String?;
  return item;
}

void _publishClosing(
  List<ReceiptItem> items, [
  List<SysTotal> sys = const <SysTotal>[],
]) {
  final sums = <int, int>{};
  final bad = <int>{};
  for (final it in items) {
    if (!it.counts) continue;
    final n =
        it.orderNum ?? (it.tid != null ? terminals[it.tid]?.orderNum : null);
    if (n == null) continue;
    final t = it.txn;
    if (t == null) {
      bad.add(n);
      continue;
    }
    sums[n] = (sums[n] ?? 0) + t;
  }
  for (final n in bad) {
    sums.remove(n);
  }
  batchTxnByNum = Map<int, int>.from(sums);
  final amts = <int, double>{};
  final badAmt = <int>{};
  for (final it in items) {
    if (!it.counts) continue;
    final n =
        it.orderNum ?? (it.tid != null ? terminals[it.tid]?.orderNum : null);
    if (n == null) continue;
    if (!it.ok || it.amount <= 0) {
      badAmt.add(n);
      continue;
    }
    amts[n] = (amts[n] ?? 0) + it.amount;
  }
  for (final n in badAmt) {
    amts.remove(n);
  }
  batchAmtByNum = amts;
  // ترمنل صورة السيستم المقروء غلط في رقم واحد: يتصحح بالمبلغ قبل ما نربطه بالماكينات
  _logSysFixes(reconcileSysTids(sys, batchAmtByTidOf(items)));
  // عدد إيصالات صورة السيستم (إيصالات إلكترونية) أدق من مجموع الباتشات: بيغلب لو موجود (أحدث صورة لكل ترمنل)
  final latest = <String, SysTotal>{};
  for (final sy in sys) {
    if (sy.tid == null || sysCountOf(sy) == null) continue;
    final p = latest[sy.tid!];
    if (p == null || sy.printed.compareTo(p.printed) > 0) latest[sy.tid!] = sy;
  }
  final sysMap = <int, int>{};
  for (final e in latest.entries) {
    final n = terminals[e.key]?.orderNum;
    if (n != null) {
      sums[n] = sysCountOf(e.value)!;
      // v113: العدد اللي اتكتب بإيدك بيغلب في تبويب إيصالات الدفع كمان (كان بيفضل «—»)
      final shown = sysPayCountOf(e.value);
      if (shown != null) sysMap[n] = shown; // تبويب إيصالات الدفع يفضل على الإلكتروني زي ما هو
    }
  }
  // v113: لو عدد السيستم في تبويب إيصالات الدفع اتغير (زي تعديل يدوي) لازم التبويب يتحدث حتى لو أعداد التقفيل زي ما هي
  final prevSys = sysTxnByNum;
  var sysChanged = prevSys.length != sysMap.length;
  if (!sysChanged) {
    for (final e in sysMap.entries) {
      if (prevSys[e.key] != e.value) {
        sysChanged = true;
        break;
      }
    }
  }
  sysTxnByNum = sysMap;
  final latestAmt = <String, SysTotal>{};
  for (final sy in sys) {
    if (sy.tid == null || sy.amount == null) continue;
    final p = latestAmt[sy.tid!];
    if (p == null || sy.printed.compareTo(p.printed) > 0)
      latestAmt[sy.tid!] = sy;
  }
  final sysAmts = <int, double>{};
  for (final e in latestAmt.entries) {
    final n = terminals[e.key]?.orderNum;
    if (n != null && e.value.amount != null) sysAmts[n] = e.value.amount!;
  }
  sysAmtByNum = sysAmts;
  final cur = closingTxn.value;
  var same = cur.length == sums.length;
  if (same) {
    for (final e in sums.entries) {
      if (cur[e.key] != e.value) {
        same = false;
        break;
      }
    }
  }
  if (same && !sysChanged) return;
  WidgetsBinding.instance.addPostFrameCallback(
    (_) => closingTxn.value = Map<int, int>.from(sums),
  );
}

// تأكيد قبل الإرسال لو فيه حاجات لسه مفتوحة
Future<bool> confirmSend(
  BuildContext context, {
  int review = 0,
  int missing = 0,
  int pending = 0,
}) async {
  if (review == 0 && missing == 0 && pending == 0) return true;
  final ar = AppSettings.of(context).isAr;
  final lines = <String>[
    if (review > 0) (ar ? '• $review محتاج مراجعة' : '• $review need review'),
    if (missing > 0)
      (ar ? '• $missing ماكينة ناقصة' : '• $missing missing machine(s)'),
    if (pending > 0)
      (ar ? '• $pending لسه ما اتعدّش' : '• $pending not counted yet'),
  ];
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: w.Text(ar ? 'لسه فيه حاجات مفتوحة' : 'Some things are still open'),
      content: w.Text(
        '${lines.join('\n')}\n\n${ar ? 'تبعت برضه؟' : 'Send anyway?'}',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: w.Text(ar ? 'رجوع' : 'Back'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: w.Text(ar ? 'ابعت برضه' : 'Send anyway'),
        ),
      ],
    ),
  );
  return r == true;
}

// رجّع كل الإعدادات للافتراضي: المظهر واللغة واللون، الفولدرات (المصدر والمخرجات)، الفترة، الفحص التلقائي،
// طرق العد، التطبيقات الافتراضية. مش بيمس: الإيصالات والنتايج والتصحيحات والملفات.
Future<void> resetAllSettings(BuildContext context) async {
  final ar = AppSettings.of(context).isAr;
  final m = ScaffoldMessenger.of(context);
  if (homeBusyG || machBusyG) {
    m.showSnackBar(
      SnackBar(
        content: w.Text(
          ar
              ? 'استنى لحد ما المعالجة تخلص أو وقّفها الأول.'
              : 'Wait for processing to finish or stop it first.',
        ),
      ),
    );
    return;
  }
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: w.Text(
        ar ? 'رجّع كل الإعدادات للافتراضي؟' : 'Reset all settings to default?',
      ),
      content: w.Text(
        ar
            ? 'هيرجع للافتراضي:\n• المظهر واللغة واللون\n• فولدر المصدر وفولدر المخرجات\n• الفترة (اليوم)\n• الفحص التلقائي والصور المقلوبة\n• طرق العد\n• التطبيقات الافتراضية للفتح\n\nمش هيتمس: الإيصالات ونتايج الفحص والتصحيحات والملفات.'
            : 'Will be reset:\n• Theme, language and color\n• Source and output folders\n• Period (today)\n• Auto-scan and flipped-image scan\n• Counting methods\n• Default apps for opening files\n\nNot touched: receipts, scan results, corrections and files.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: w.Text(ar ? 'إلغاء' : 'Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: w.Text(ar ? 'رجّع للافتراضي' : 'Reset'),
        ),
      ],
    ),
  );
  if (ok != true) return;
  resetCountDefaults();
  try {
    final cfg = _readCfg();
    for (final k in const [
      'folder',
      'out',
      'pdfDir',
      'mOut',
      'autoScan',
      'autoScanM',
      'fastCount',
      'dualCount',
      'parallelCount',
      'countEngine',
      'countMethod',
      'redFixCount',
      'consensusGuard',
      'par3Count',
      'defFolder',
      'defImage',
      'defPdf',
      'batteryAsked',
    ]) {
      cfg.remove(k);
    }
    _writeCfg(cfg);
  } catch (_) {}
  sharedDays.value = 0;
  appSettings.setMode(ThemeMode.system);
  appSettings.setLang(null);
  appSettings.setSeed(kDefaultSeed);
  settingsResetSignal.value++;
  m.showSnackBar(
    SnackBar(
      content: w.Text(
        appSettings.isAr
            ? 'رجعت كل الإعدادات للافتراضي ✓'
            : 'All settings reset to default ✓',
      ),
    ),
  );
}

// مسح كل حاجة: ملفات الإخراج + الصور + نتايج الفحص + التصحيحات + اللوج + الكاش والملفات المؤقتة (الإعدادات واللغة والثيم بيفضلوا)
Future<void> wipeEverything(BuildContext context) async {
  final ar = AppSettings.of(context).isAr;
  final m = ScaffoldMessenger.of(context);
  if (homeBusyG || machBusyG) {
    m.showSnackBar(
      SnackBar(
        content: w.Text(
          ar
              ? 'استنى لحد ما المعالجة تخلص أو وقّفها الأول.'
              : 'Wait for processing to finish or stop it first.',
        ),
      ),
    );
    return;
  }
  final ok = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: w.Text(ar ? 'مسح كل حاجة؟' : 'Wipe everything?'),
      content: w.Text(
        ar
            ? 'هيتمسح نهائي:\n• ملفات الإخراج (الإكسيل والـ PDF)\n• الصور المرتبة والنسخ المتسمية لإيصالات الدفع\n• نتايج الفحص والتصحيحات المحفوظة\n• اللوج\n• الكاش والملفات المؤقتة\n\nمش هيتمس: ملفات واتساب الأصلية، والإعدادات (اللغة والثيم والفولدرات).'
            : 'This will permanently delete:\n• Output files (Excel and PDF)\n• Sorted images and renamed payment receipt copies\n• Scan results and saved corrections\n• The log\n• Cache and temporary files\n\nNot touched: original WhatsApp files and settings (language, theme, folders).',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: w.Text(ar ? 'إلغاء' : 'Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: Theme.of(ctx).colorScheme.error,
            foregroundColor: Theme.of(ctx).colorScheme.onError,
          ),
          onPressed: () => Navigator.pop(ctx, true),
          child: w.Text(ar ? 'امسح كل حاجة' : 'Wipe everything'),
        ),
      ],
    ),
  );
  if (ok != true) return;

  var files = 0;
  var bytes = 0;
  bool delFile(File f) {
    try {
      bytes += f.lengthSync();
      f.deleteSync();
      files++;
      return true;
    } catch (_) {
      return false;
    }
  }

  void wipeTree(String path) {
    try {
      final d = Directory(path);
      if (!d.existsSync()) return;
      for (final e in d.listSync(recursive: true, followLinks: false)) {
        if (e is File) delFile(e);
      }
      try {
        d.deleteSync(recursive: true);
      } catch (_) {}
    } catch (_) {}
  }

  void wipeFlat(String path, bool Function(File) only) {
    try {
      final d = Directory(path);
      if (!d.existsSync()) return;
      for (final e in d.listSync(followLinks: false)) {
        if (e is File && only(e)) delFile(e);
      }
    } catch (_) {}
  }

  bool appOut(File f) {
    final n = baseName(f.path);
    final l = n.toLowerCase();
    return n == 'review_report.txt' ||
        n == 'ocr_debug.txt' ||
        ((l.endsWith('.xlsx') || l.endsWith('.pdf')) &&
            _normAr(n).contains('اسكندري'));
  }

  final protectedDirs = <String>{
    root,
    baseDir,
    '$root/Download',
    '$root/Documents',
    '$root/DCIM',
    '$root/Pictures',
  };
  for (final dir in {outputDir, defaultOutputDir}) {
    if (protectedDirs.contains(dir)) {
      wipeFlat(dir, appOut);
    } else if (dir == defaultOutputDir) {
      wipeTree(dir);
    } else {
      wipeFlat(dir, (f) => true);
    }
  }
  wipeTree(rawImagesDir);
  wipeTree('$baseDir/.scans');
  wipeTree('$baseDir/.manual_scans');
  wipeTree(tmpDir);
  wipeTree(mTmpDir);
  wipeTree(defaultMDest);
  // نسخ إيصالات الدفع المتسمية لو الفولدر مخصص
  try {
    final dest = loadMOut();
    if (dest != defaultMDest) {
      for (final r in loadMState()) {
        final p = r.openPath;
        if (r.newName != null &&
            p != null &&
            p != r.srcPath &&
            p.startsWith(dest)) {
          final f = File(p);
          if (f.existsSync()) delFile(f);
        }
        r.ctl.dispose();
      }
    }
  } catch (_) {}
  for (final p in [
    fixPath,
    cropStorePath,
    mergeStorePath,
    mStatePath,
    closingStatePath,
    '$baseDir/id_debug.txt',
  ]) {
    final f = File(p);
    if (f.existsSync()) delFile(f);
  }
  try {
    final cfg = _readCfg();
    cfg.remove('doneM');
    _writeCfg(cfg);
  } catch (_) {}
  // الكاش والملفات المؤقتة بتاعة التطبيق
  try {
    for (final e in Directory.systemTemp.listSync(followLinks: false)) {
      if (e is File) {
        delFile(e);
      } else if (e is Directory) {
        wipeTree(e.path);
      }
    }
  } catch (_) {}
  imageCache.clear();
  imageCache.clearLiveImages();
  await clearScanCache();
  closingTxn.value = <int, int>{};
  sysTxnByNum = <int, int>{};
  batchTxnByNum = <int, int>{};
  batchAmtByNum = <int, double>{};
  sysAmtByNum = <int, double>{};
  machCountByNum = <int, int>{};
  wipeSignal.value++;
  final mb = (bytes / 1048576).toStringAsFixed(1);
  m.showSnackBar(
    SnackBar(
      content: w.Text(
        ar
            ? 'تم المسح: $files ملف ($mb ميجا) 🧹'
            : 'Wiped: $files files ($mb MB) 🧹',
      ),
    ),
  );
}

final ValueNotifier<int> sharedDays = ValueNotifier<int>(
  0,
); // الفترة (اليوم/يومين/...) واحدة للتابين
final ValueNotifier<int> homeBadge = ValueNotifier<int>(
  0,
); // عدد اللي محتاج مراجعة في التقفيل
final ValueNotifier<int> machBadge = ValueNotifier<int>(
  0,
); // عدد اللي محتاج مراجعة في إيصالات الدفع

void _syncBadge(ValueNotifier<int> n, int v) {
  if (n.value == v) return;
  WidgetsBinding.instance.addPostFrameCallback((_) => n.value = v);
}

// ColorScheme من ألوان ثيم A2R SYSTEM
ColorScheme paletteScheme(int idx, Brightness b) {
  final i = (idx >= 0 && idx < kPalDark.length) ? idx : kDefaultSeed;
  final dark = b == Brightness.dark;
  final p = dark ? kPalDark[i] : kPalLight[i];
  final base = ColorScheme.fromSeed(seedColor: p.acc, brightness: b);
  Color mix(Color x, Color y, double t) => Color.lerp(x, y, t)!;
  return base.copyWith(
    primary: p.acc,
    onPrimary: p.onAcc,
    primaryContainer: mix(p.card, p.acc, dark ? 0.30 : 0.20),
    onPrimaryContainer: p.text,
    tertiary: p.acc2,
    error: p.bad,
    surface: p.bg,
    onSurface: p.text,
    onSurfaceVariant: p.muted,
    surfaceContainerLowest: dark ? mix(p.bg, Colors.black, 0.25) : Colors.white,
    surfaceContainerLow: p.card,
    surfaceContainer: dark ? mix(p.card, p.text, 0.035) : p.sub,
    surfaceContainerHigh: dark ? mix(p.card, p.text, 0.06) : p.card,
    surfaceContainerHighest: dark ? mix(p.card, p.text, 0.10) : mix(p.bg, p.text, 0.07),
    outline: mix(p.bg, p.muted, 0.65),
    outlineVariant: p.line,
  );
}

ThemeData _buildTheme(Brightness b) {
  final cs = paletteScheme(appSettings.seedIndex, b);
  return ThemeData(
    useMaterial3: true,
    colorScheme: cs,
    scaffoldBackgroundColor: cs.surface,
    appBarTheme: AppBarTheme(
      backgroundColor: cs.surface,
      foregroundColor: cs.onSurface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 1,
    ),
    cardTheme: CardThemeData(
      elevation: 0,
      color: cs.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: cs.outlineVariant),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: cs.surfaceContainer,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      indicatorColor: cs.primary.withAlpha(46),
      indicatorShape: const StadiumBorder(),
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      iconTheme: WidgetStateProperty.resolveWith(
        (st) => IconThemeData(
          size: 24,
          color: st.contains(WidgetState.selected)
              ? cs.primary
              : cs.onSurfaceVariant,
        ),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (st) => TextStyle(
          fontSize: kFsSm,
          fontWeight: st.contains(WidgetState.selected)
              ? FontWeight.w700
              : FontWeight.w500,
          color: st.contains(WidgetState.selected)
              ? cs.onSurface
              : cs.onSurfaceVariant,
        ),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
    ),
    // أزرار بنفس الشكل والارتفاع في كل التطبيق
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 44),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(0, 44),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        side: BorderSide(color: cs.outline),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: cs.surfaceContainerHigh,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: cs.surfaceContainerLow,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: cs.surfaceContainerHigh,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
    chipTheme: ChipThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      side: BorderSide(color: cs.outlineVariant),
    ),
    dividerTheme: DividerThemeData(
      color: cs.outlineVariant,
      space: 1,
      thickness: 1,
    ),
  );
}

class _LangScope extends InheritedNotifier<AppSettings> {
  const _LangScope({
    Key? key,
    required AppSettings notifier,
    required Widget child,
  }) : super(key: key, notifier: notifier, child: child);
}

// ───────────────────── الترجمة (عربي ← إنجليزي) ─────────────────────
// النصوص مكتوبة بالعربي في الكود، وبتتترجم وقت العرض لما اللغة تكون إنجليزي.
// أي نص عربي مش موجود في القاموس بيفضل زي ما هو.
class Text extends StatelessWidget {
  const Text(
    this.data, {
    super.key,
    this.style,
    this.textAlign,
    this.textDirection,
    this.softWrap,
    this.overflow,
    this.maxLines,
  });

  final String data;
  final TextStyle? style;
  final TextAlign? textAlign;
  final TextDirection? textDirection;
  final bool? softWrap;
  final TextOverflow? overflow;
  final int? maxLines;

  @override
  Widget build(BuildContext context) {
    AppSettings.of(context);
    return w.Text(
      tr(data),
      style: style,
      textAlign: textAlign,
      textDirection: textDirection,
      softWrap: softWrap,
      overflow: overflow,
      maxLines: maxLines,
    );
  }
}

const String _arL =
    '\u0621-\u063A\u0641-\u064A\u064B-\u0652\u0671-\u06D3\u0640';
final RegExp _hasArabic = RegExp('[$_arL]');
final Map<String, String> _trCache = {};
late final List<RegExp> _ruleRes = [for (final r in _kEnRules) RegExp(r[0])];
late final List<RegExp> _phraseRes = [
  for (final p in _kEnPhrases)
    RegExp('(?<![$_arL])${RegExp.escape(p[0])}(?![$_arL])'),
];

// الوقت المستغرق في الفحص: "3 دقيقة و 25 ثانية" أو "40 ثانية"
String fmtElapsed(Duration d) {
  final m = d.inMinutes;
  final sec = d.inSeconds % 60;
  return m > 0 ? '$m دقيقة و $sec ثانية' : '$sec ثانية';
}

bool _isFinalScanStatus(String s) =>
    s.startsWith('اكتمل العد') ||
    s.startsWith('تمت التسمية') ||
    s.startsWith('اتوقف') ||
    s.startsWith('تم فحص');

String tr(String s) {
  if (s.isEmpty || appSettings.isAr || !_hasArabic.hasMatch(s)) return s;
  final cached = _trCache[s];
  if (cached != null) return cached;
  final r = _translateEn(s);
  if (_trCache.length > 3000) _trCache.clear();
  _trCache[s] = r;
  return r;
}

String _translateEn(String s) {
  final ex = _kEnExact[s];
  if (ex != null) return ex;
  var out = s;
  for (var i = 0; i < _ruleRes.length; i++) {
    final rep = _kEnRules[i][1];
    out = out.replaceAllMapped(_ruleRes[i], (m) {
      var t = rep;
      for (var g = 1; g <= m.groupCount; g++) {
        t = t.replaceAll('{$g}', m.group(g) ?? '');
      }
      return t;
    });
  }
  for (var i = 0; i < _phraseRes.length; i++) {
    final en = _kEnPhrases[i][1];
    out = out.replaceAllMapped(_phraseRes[i], (_) => en);
  }
  return out.replaceAll('،', ',').replaceAll('؟', '?');
}

const Map<String, String> _kEnExact = {
  'فحص التقفيل': 'Scan closing',
  'فحص إيصالات الدفع': 'Scan payment receipts',
  'فحص الكل': 'Scan all',
  'عد متوازي': 'Parallel count',
  'يدوي': 'Manual',
  'العد المزدوج (طريقتين للعد ومقارنتهم)': 'Dual count (two methods, compared)',
  'عد متوازي (الأسرع)': 'Parallel count (fastest)',
  'تدقيق مزدوج (قراءة تانية لآخر صفحة - أدق وأبطأ شوية)':
      'Double check (re-read the last page - more accurate, a bit slower)',
  'اليوم': 'Today',
  'الكل': 'All',
  'تمام': 'OK',
  'لا': 'No',
  'إلغاء': 'Cancel',
  'مسح': 'Delete',
  'حفظ': 'Save',
  'عرض': 'View',
  'الصح': 'Correct',
  'تغيير': 'Change',
  'تجريبي': 'Dev',
  'يومين': '2 days',
  '؟': '?',
  'صح ✓': 'Correct ✓',
  'غلط ✗': 'Wrong ✗',
  'المزيد': 'More',
  'المصدر': 'Source',
  'الإخراج': 'Output',
  'واتساب': 'WhatsApp',
  'إكسيل': 'Excel',
  'تدوير': 'Rotate',
  'قص': 'Crop',
  'قص ✓': 'Crop ✓',
  'إضافة باتش': 'Add batch',
  'ضم باتش من صورة تانية': 'Merge batch from another image',
  'قص الباتش': 'Crop batch',
  'تطبيق على الـ PDF': 'Apply to PDF',
  'تلقائي': 'Auto',
  'مسح القص اليدوي': 'Clear manual crop',
  'السابق': 'Previous',
  'التالي': 'Next',
  'إيقاف': 'Stop',
  'مراجعة': 'Review',
  'ماكينة': 'Machine',
  'الاسكندريه': 'Alexandria',
};

const List<List<String>> _kEnRules = [
  [r'(\d+) من (\d+)', '{1} of {2}'],
  [r'إيصال (\d+) بتاريخ', 'Receipt {1} dated'],
  [r'ناقص (\d+) ماكينة', 'missing {1} machine(s)'],
  [r'مراجعة (\d+) / (\d+)', 'Review {1} / {2}'],
  [r'فاضل (\d+) لسه', '{1} remaining'],
  [r'(\d+) دقيقة و (\d+) ثانية', '{1} min {2} sec'],
  [r'(\d+) ثانية', '{1} sec'],
];

// مرتبة من الأطول للأقصر علشان العبارات الطويلة تتبدّل الأول
const List<List<String>> _kEnPhrases = [
  ['بدأ فحص التقفيل', 'Closing scan started'],
  ['بدأ فحص إيصالات الدفع', 'Payment receipts scan started'],
  ['انتهى فحص التقفيل', 'Closing scan finished'],
  ['انتهى فحص إيصالات الدفع', 'Payment receipts scan finished'],
  ['اتوقف فحص التقفيل', 'Closing scan stopped'],
  ['اتوقف فحص إيصالات الدفع', 'Payment receipts scan stopped'],
  ['فحص التقفيل وقف بخطأ', 'Closing scan failed with an error'],
  ['ضمن الفحص الشامل', 'part of the full scan'],
  ['صور محددة يدوياً', 'manually selected images'],
  ['ملفات محددة يدوياً', 'manually selected files'],

  ['متوازي (تجريبي)', 'parallel (experimental)'],
  ['متوازي', 'parallel'],
  ['الوقت المستغرق:', 'Time taken:'],
  [
    'Terminal ID مش واضح، الوحدة اتحددت من Merchant ID/الاسم جوه الـ PDF، راجع',
    'Terminal ID unclear; unit determined from Merchant ID/name inside the PDF, review',
  ],
  [
    'الملف ده مش واضح إنه إيصال ماكينة (قراءة ضعيفة للـ Terminal ID)، راجعه',
    'This file does not look like a machine receipt (weak Terminal ID reading), review it',
  ],
  [
    'الوحدة اتحددت بالاسم/الميرشانت فقط - اتأكد من الماكينة واضغط حفظ',
    'Unit was determined by name/merchant only - verify the machine and tap Save',
  ],
  [
    'اضغط "فحص التقفيل" لسحب الصور وتوليد الإكسيل والـ PDF.',
    'Tap "Scan closing" to collect the images and generate the Excel and PDF.',
  ],
  [
    'التطبيق اتجاهل الصورة دي لأن شكلها إيصال دفع أو مستند مش باتش',
    'The app ignored this image because it looks like a payment receipt or a document, not a batch',
  ],
  [
    'اضغط "فحص إيصالات الدفع" لفحص إيصالات الدفع من مستندات واتساب.',
    'Tap "Scan payment receipts" to scan payment receipts from WhatsApp documents.',
  ],
  [
    'مفيش صور (في الفترة المحددة) ولا ملفات PDF في المجلد المختار',
    'No images (in the selected period) and no PDF files in the selected folder',
  ],
  [
    'العد وقف أكتر من مرة (التطبيق اتقفل). من ⋮ اختار إعادة العد',
    'Counting stopped more than once (the app closed). From ⋮ choose Recount',
  ],
  [
    'مش محسوب في الإجمالي لحد ما تقرر. زوّم على الباتش وقارن',
    'Not counted in the total until you decide. Zoom in on the batch and compare',
  ],
  [
    'اتعمل لها PDF منفصل لكل يوم، ومش داخلة في إجماليات يوم',
    'a separate PDF was created for each day, and they are not included in the totals of day',
  ],
  [
    'زوّم وشوف: لو باتش حقيقي ادخله وكمّل المبلغ والماكينة',
    'Zoom in and check: if it is a real batch, enter it and fill in the amount and machine',
  ],
  [
    'الـ PDF اتعرّف على نفس ماكينة ملف تاني، اتسمّى ماكينة',
    'The PDF was identified as the same machine as another file, named machine',
  ],
  [
    'وهتتمسح نتيجة الفحص. (ملفات واتساب الأصلية مش هتتمس)',
    'The scan result will also be deleted. (Original WhatsApp files will not be touched)',
  ],
  [
    'ظهرت في صورة تانية بمبلغ مختلف - اتحسبت كباتش إضافي',
    'appeared in another image with a different amount - counted as an extra batch',
  ],
  [
    'فيه إيصال إقفال/ملخص/إعادة طباعة (اتجاهل ومش معدود)',
    'Contains a closing/summary/reprint receipt (ignored, not counted)',
  ],
  [
    'فولدر الإخراج ده عام، فهيتمسح بس ملفات التطبيق منه',
    'this output folder is shared, so only the app files will be deleted from it',
  ],
  [
    'عدد إيصالات الدفع: لسه ما اتعدّش (اضغط فحص إيصالات الدفع)',
    'Payment receipts count: not counted yet (tap Scan payment receipts)',
  ],
  [
    'مش لاقي فولدر مستندات واتساب. اختار فولدر بإيدك',
    'Could not find the WhatsApp documents folder. Pick a folder manually',
  ],
  [
    'اتجاهلته: شكله إيصال دفع/مستند مش باتش - راجعه',
    'Ignored: looks like a payment receipt/document, not a batch - review it',
  ],
  [
    'ملف لسه ما اتعدّش، اضغط "فحص إيصالات الدفع" وهيكمّل من مكانه',
    'file(s) not counted yet, tap "Scan" and it will continue where it left off',
  ],
  [
    'يجب منح إذن الوصول إلى جميع الملفات للمتابعة',
    'You must grant all-files access to continue',
  ],
  [
    'لا توجد صور في مجلد الواتساب بالفترة المحددة',
    'No images in the WhatsApp folder for the selected period',
  ],
  [
    'تعذر العثور على مجلد صور الواتساب تلقائياً',
    'Could not find the WhatsApp images folder automatically',
  ],
  [
    'مش قادر أقرا المبلغ أو الوحدة - اضغط تعديل',
    'Cannot read the amount or the unit - tap Edit',
  ],
  [
    'ممكن إيصالات ناقصة أو مش اتقرت، راجع الملف',
    'possibly missing receipts or unread ones, check the file',
  ],
  [
    'ملف لسه ما اتعدّش. اضغط "فحص إيصالات الدفع" لما تحب',
    'file(s) not counted yet. Tap "Scan payment receipts" when you want',
  ],
  [
    'الماكينة/الوحدة اتحددت تلقائياً - اتأكد',
    'Machine/unit was determined automatically - verify',
  ],
  [
    'مشكوك إنه مكرر - مش محسوب لحد ما تراجعه',
    'Possible duplicate - not counted until reviewed',
  ],
  [
    'صورة، ولم يتم العثور على إيصالات مطابقة',
    'image(s), and no matching receipts were found',
  ],
  [
    'صفحة فشلت قراءتها، العدد ممكن يكون ناقص',
    'page(s) failed to read, the count may be incomplete',
  ],
  [
    'كل الملفات في الفترة دي اتفحصت قبل كده',
    'All files in this period were already scanned',
  ],
  [
    'جاري توليد الملفات وتحديث الشيتات...',
    'Generating files and updating sheets...',
  ],
  [
    'لازم تسمح بالوصول لكل الملفات الأول',
    'You need to allow access to all files first',
  ],
  [
    'الملف مش موجود. شغّل المعالجة الأول',
    'File not found. Run the processing first',
  ],
  [
    'مراجعة التكرار وترقيم الماكينات...',
    'Checking duplicates and numbering machines...',
  ],
  [
    'الوحدة اتحددت بالاسم/الميرشانت فقط',
    'Unit was determined by name/merchant only',
  ],
  [
    'اسحب أي ملف لتعليمه: صح ✓ أو غلط ✗',
    'Swipe any file to mark it: correct ✓ or wrong ✗',
  ],
  [
    'مقدرتش أفتح الفولدر. المسار اتنسخ',
    'Could not open the folder. Path copied',
  ],
  [
    'تقرير إيصالات الإسكندرية (الرسمي)',
    'Alexandria receipts report (official)',
  ],
  [
    'لم يتم إنشاء ملفات بعد لمشاركتها',
    'No files have been created yet to share',
  ],
  [
    'ولا مضاف للتطبيق)، فمتعملش إكسيل',
    'nor added to the app), so no Excel was created',
  ],
  [
    'مفيش صور. بدوّر على ملف PDF اسمه',
    'No images. Looking for a PDF file named',
  ],
  [
    'مش قادر أعرف الماكينة من الـ PDF',
    'Cannot identify the machine from the PDF',
  ],
  [
    'ملفات المراجعة غير متاحة حالياً',
    'Review files are not available right now',
  ],
  [
    'مشكوك إنه مكرر (نفس مبلغ ماكينة',
    'Possible duplicate (same amount as machine',
  ],
  ['مش قادر أعرف التاريخ من الـ PDF', 'Cannot identify the date from the PDF'],
  ['استبعدته قبل كده - تقدر ترجّعه', 'excluded earlier - you can restore it'],
  ['المرشح التاني من قراءة الـ PDF', 'second candidate from reading the PDF'],
  ['مفيش لوج لسه. شغّل الفحص الأول', 'No log yet. Run the scan first'],
  ['جاري البحث عن مجلدات الصور...', 'Searching for image folders...'],
  ['إعادة تسمية الصور وترتيبها...', 'Renaming and sorting images...'],
  [
    'اضغط "فحص إيصالات الدفع" لعدّ إيصالاته',
    'Tap "Scan payment receipts" to count its receipts',
  ],
  ['صفحات الطريقتين اختلفوا فيها:', 'Pages where the two methods differ:'],
  [
    'اتعلّم للعد. اضغط "فحص إيصالات الدفع".',
    'Marked for counting. Tap "Scan payment receipts".',
  ],
  ['مشكوك إنه مكرر: نفس الماكينة', 'Possible duplicate: same machine'],
  [
    'اضغط "فحص إيصالات الدفع" لعدّ إيصالات',
    'Tap "Scan payment receipts" to count receipts of',
  ],
  ['صفحات ما لقيتش فيها إيصالات:', 'Pages with no receipts found:'],
  ['العد: سريع ← الدقيق (القديم)', 'Counting: fast, then precise (old)'],
  ['عدد إيصالات الدفع: بيتعدّ...', 'Payment receipts count: counting...'],
  ['تم توليد ملف الـ PDF المجمع', 'Combined PDF file generated'],
  [
    'رقم الماكينة اتحدد تلقائياً',
    'Machine number was determined automatically',
  ],
  [
    'مش مكرر - احتسبه باتش إضافي',
    'Not a duplicate - count it as an extra batch',
  ],
  ['إيصال (رقمه مش واضح) بتاريخ', 'Receipt (number unclear) dated'],
  ['مفيش ملفات مسمّاة لمشاركتها', 'No named files to share'],
  ['مفيش ملفات PDF في الفترة دي', 'No PDF files in this period'],
  ['مش قادر أكتب في الفولدر ده', 'Cannot write to this folder'],
  ['مفيش إيصالات محتاجة مراجعة', 'No receipts need review'],
  ['صورة متجاهلة - محتاجة قرار', 'Ignored image - needs a decision'],
  ['مفيش برنامج يفتح الملف ده', 'No app can open this file'],
  ['فيه إيصالات بتواريخ تانية', 'There are receipts with other dates'],
  ['فحص الصور المقلوبة (أبطأ)', 'Check rotated images (slower)'],
  ['جاري فحص إيصالات الدفع...', 'Scanning payment receipts...'],
  ['واتساب - مستندات (تلقائي)', 'WhatsApp - documents (auto)'],
  ['تقرير إيصالات الإسكندرية', 'Alexandria receipts report'],
  ['جاري تجهيز صفحات الـ PDF', 'Preparing PDF pages'],
  ['الإيصال ده مستبعد (مكرر)', 'This receipt is excluded (duplicate)'],
  ['مفيش برنامج يفتح الـ PDF', 'No app can open the PDF'],
  ['مش قادر أفتح الفولدر ده', 'Cannot open this folder'],
  ['انتهى فحص إيصالات الدفع', 'Payment receipts scan finished'],
  ['جاري البحث عن ملفات PDF', 'Searching for PDF files'],
  ['مش محسوب لحد ما تراجعه', 'not counted until you review it'],
  ['إجمالي بعيد عن المعتاد', 'Total far from usual'],
  ['القراءة التانية للمبلغ', 'The second amount reading'],
  ['صورة من الصور المرتبة', 'image(s) from the sorted images'],
  ['اختر الماكينة (1..25)', 'Select machine (1..25)'],
  ['جاري فحص الإيصالات...', 'Scanning receipts...'],
  ['ولا يوجد ملف PDF باسم', 'and there is no PDF file named'],
  ['لو المبلغ صح اضغط حفظ', 'if the amount is correct, tap Save'],
  ['ده إيصال أنهي ماكينة؟', 'Which machine is this receipt for?'],
  ['الملف الأصلي مش موجود', 'Original file not found'],
  ['ماكينات ما وصلش ملفها', 'Machines with no file received'],
  ['تعديل بيانات الإيصال', 'Edit receipt data'],
  ['راجعه من زر المراجعة', 'review it using the review button'],
  ['المصدر: رجوع لواتساب', 'Source: back to WhatsApp'],
  ['بدء المعالجة الشاملة', 'Run full processing'],
  ['بينما أغلب الإيصالات', 'while most receipts are'],
  ['افتح الفولدر بواسطة', 'Open folder with'],
  ['المبلغ يحتاج مراجعة', 'Amount needs review'],
  ['إيصال مكرر للماكينة', 'Duplicate receipt for machine'],
  ['مقدرتش أدوّر الصورة', 'Could not rotate the image'],
  ['اتأكد منه واضغط حفظ', 'verify it and tap Save'],
  ['للمراجعة (مش معدود)', 'For review (not counted)'],
  ['راجعها لو العدد مهم', 'check them if the count matters'],
  ['العد: دقيق ← السريع', 'Counting: precise, then fast'],
  ['متصفح ملفات النظام', 'System file browser'],
  ['حفظ وتحديث الملفات', 'Save and update files'],
  ['بقرأ صفحات ملف PDF', 'Reading pages of PDF file'],
  ['راجع المبلغ يدوياً', 'check the amount manually'],
  ['الإخراج: الافتراضي', 'Output: default'],
  ['اختيار هذا الفولدر', 'Choose this folder'],
  ['مستبعد (علامة غلط)', 'Excluded (marked wrong)'],
  ['عدد إيصالات الدفع:', 'Payment receipts count:'],
  ['إلغاء علامة صح/غلط', 'Clear correct/wrong mark'],
  ['مش موجود في فولدر', 'not found in folder'],
  ['الوحدة غير معروفة', 'Unknown unit'],
  ['فتح فولدر الإخراج', 'Open output folder'],
  ['التاريخ صح - سيبه', 'The date is correct - keep it'],
  ['مش تبع نفس اليوم:', 'Not from the same day:'],
  ['بس التسمية ماكينة', 'but the naming says machine'],
  ['لوج إيصالات الدفع', 'Payment receipts log'],
  ['ميناء الإسكندرية', 'Alexandria Port'],
  ['الأيام اللي فاتت', 'previous days'],
  ['تم توليد الإكسيل', 'Excel generated'],
  ['ملاحظات للمراجعة', 'Notes for review'],
  ['المبلغ غير مقروء', 'Amount unreadable'],
  ['مش باتش - تجاهله', 'Not a batch - ignore it'],
  ['القراءة التانية:', 'Second reading:'],
  ['أرقام مش لاقيها:', 'Numbers not found:'],
  ['ملف على إنهم صح؟', 'file(s) as correct?'],
  ['ملف ونتيجة الفحص', 'file(s) and the scan result'],
  ['اتأكد من المبلغ', 'check the amount'],
  ['مفيش حاجة للمسح', 'Nothing to delete'],
  ['المبلغ الإجمالي', 'Total amount'],
  ['الإجمالي العام:', 'Grand total:'],
  ['المصدر: ملف PDF', 'Source: PDF file'],
  ['واتساب (تلقائي)', 'WhatsApp (auto)'],
  ['وحدة غير معروفة', 'Unknown unit'],
  ['ده باتش - ادخله', 'This is a batch - include it'],
  ['اتعرفت كمان في:', 'also identified in:'],
  ['العد لقى ماكينة', 'Counting found machine'],
  ['الملف مش موجود', 'File not found'],
  ['ملف من الإخراج', 'file(s) from the output'],
  ['تقرير المراجعة', 'Review report'],
  ['فشل ملء القالب', 'Failed to fill the template'],
  ['ماكينات ناقصة:', 'Missing machines:'],
  ['مشكوك إنه مكرر', 'possible duplicate'],
  ['رجّعه (احتسبه)', 'Restore (count it)'],
  ['اكتب مبلغ صحيح', 'Enter a valid amount'],
  ['مكرر - استبعده', 'Duplicate - exclude it'],
  ['اختار الماكينة', 'Select machine'],
  ['اتسمّى، إجمالي', 'named, total'],
  ['تحديد الماكينة', 'Set machine'],
  ['إيصالات الدفع', 'Payment receipts'],
  ['إجمالي ماكينة', 'Total of machine'],
  ['بعيد عن متوسط', 'is far from the average of'],
  ['مستبعد (مكرر)', 'Excluded (duplicate)'],
  ['رقم الماكينة:', 'Machine number:'],
  ['ماكينات ناقصة', 'Missing machines'],
  ['تاريخ الإيصال', 'Receipt date'],
  ['اتسمّى ماكينة', 'Named machine'],
  ['ملف مسمّى من:', 'named file(s) from:'],
  ['اتسمّى واتنسخ', 'named and copied'],
  ['تعريف الملفات', 'Identifying files'],
  ['عدّ الإيصالات', 'Counting receipts'],
  ['مديرية الأمن', 'Security Directorate'],
  ['قراءة تانية:', 'Second reading:'],
  ['فشلت القراءة', 'read failed'],
  ['نفس الماكينة', 'Same machine'],
  ['مستند متجاهل', 'Ignored document'],
  ['اختيار فولدر', 'Choose folder'],
  ['فشل التسمية:', 'Naming failed:'],
  ['تمت التسمية:', 'Naming done:'],
  ['فشل التعريف:', 'Identification failed:'],
  ['ناقص القراءة', 'partial read'],
  ['لوج التقفيل', 'Closing log'],
  ['تاريخ مختلف', 'Different date'],
  ['انتهى الفحص', 'Scan finished'],
  ['ونفس المبلغ', 'and the same amount'],
  ['راجع الصورة', 'check the image'],
  ['خليه بتاريخ', 'Set it to date'],
  ['حفظ والتالي', 'Save & next'],
  ['اتوقف. فاضل', 'Stopped. Remaining'],
  ['اكتمل العد:', 'Counting complete:'],
  [
    'فحص التقفيل وإيصالات الدفع مرة واحدة',
    'Scan closing & payment receipts in one go',
  ],
  ['جاري فحص التقفيل', 'Scanning closing'],
  ['جاري فحص إيصالات الدفع', 'Scanning payment receipts'],
  ['اكتمل الفحص الشامل', 'Full scan complete'],
  ['اتوقف الفحص الشامل', 'Full scan stopped'],
  ['سجل الفحص', 'Scan log'],
  ['مشاركة السجل', 'Share log'],
  ['مشاكل بس', 'Problems only'],
  ['جاري الإيقاف...', 'Stopping...'],
  ['مفيش سجلات لسه.', 'No log entries yet.'],
  ['مسح السجل؟', 'Clear the log?'],
  ['فحص شامل', 'Full scan'],
  ['يدوي', 'Manual'],
  ['تلقائي', 'Auto'],
  [
    'فحص تلقائي خفيف (يعدّ الملف الجديد لوحده ويبعتلك إشعار بالنتيجة)',
    'Light auto scan (counts each new file by itself and notifies you of the result)',
  ],
  [
    'فحص تلقائي خفيف (يفحص الإيصال الجديد لوحده ويبعتلك إشعار بالنتيجة)',
    'Light auto scan (checks each new receipt by itself and notifies you of the result)',
  ],
  ['الباقي صح', 'Mark rest OK'],
  ['فتح الصورة', 'Open image'],
  ['إرسال الصورة', 'Send image'],
  ['إرسال الملف', 'Send file'],
  ['تغيير اللغة', 'Change language'],
  ['مصطفى كامل', 'Mostafa Kamel'],
  ['الإسكندرية', 'Alexandria'],
  ['ملء الشاشة', 'Full screen'],
  ['بس التسلسل', 'but the sequence'],
  ['آخر نتيجة:', 'Last result:'],
  ['فحص وتسمية', 'Scan & name'],
  ['إرسال الكل', 'Send all'],
  ['اتراجع: صح', 'Reviewed: correct'],
  ['إعادة العد', 'Recount'],
  ['برج العرب', 'Borg El Arab'],
  ['خدمات مصر', 'Misr Services'],
  ['مختلفة عن', 'differs from'],
  ['اتأكد منه', 'verify it'],
  ['غير مقروء', 'unreadable'],
  ['الباقي صح', 'The rest are correct'],
  ['مسح الكل', 'Delete all'],
  ['غير محدد', 'Unspecified'],
  ['للمراجعة', 'for review'],
  ['الماكينة', 'Machine'],
  ['المقروء:', 'Read:'],
  ['استخدمها', 'Use it'],
  ['فشل العد', 'Counting failed'],
  ['عدّ سريع', 'Quick count'],
  ['بدء العد', 'Start counting'],
  ['التقفيل', 'Closing'],
  ['المنتزه', 'El Montaza'],
  ['محرم بك', 'Moharram Bek'],
  ['القباري', 'El Qabbary'],
  ['ماكينات', 'Machines'],
  ['والأغلب', 'while most are'],
  ['المبلغ:', 'Amount:'],
  ['الإصدار', 'Version'],
  ['افتراضي', 'default'],
  ['التسلسل', 'Sequence'],
  ['الفترة', 'Period'],
  ['العجمي', 'El Agamy'],
  ['هتتمسح', 'Will delete'],
  ['تم مسح', 'Deleted'],
  ['ماكينة', 'Machine'],
  ['اكتمل!', 'Done!'],
  ['باتشات', 'batches'],
  ['تاريخه', 'Date'],
  ['مستبعد', 'Excluded'],
  ['تم فحص', 'Scanned'],
  ['بتاريخ', 'dated'],
  ['هتعلّم', 'Mark'],
  ['هيتمسح', 'Will delete'],
  ['الأصل:', 'Original:'],
  ['اتسمّى', 'named'],
  ['مراجعة', 'Review'],
  ['ملفات', 'files'],
  ['إيصال', 'receipt(s)'],
  ['صفحات', 'pages'],
  ['العدد', 'Count'],
  ['مقروء', 'read'],
  ['أيام', 'days'],
  ['أبيس', 'Abis'],
  ['قالب', 'Template'],
  ['باتش', 'batch'],
  ['ناقص', 'missing'],
  ['صفحة', 'page(s)'],
  ['صورة', 'image(s)'],
  ['فاضل', 'remaining'],
  ['راجع', 'review'],
  ['الكل', 'All'],
  ['كامل', 'full'],
  ['ملف', 'file(s)'],
  ['ج.م', 'EGP'],
  ['فحص', 'Scan'],
  ['فيه', 'There are'],
  ['لسه', 'yet'],
  ['أو', 'or'],
  ['و', 'and'],
  // عامة: في الآخر علشان العبارات الأطول اللي فوق تتطبق الأول
  ['إيصال/صورة', 'receipts/images'],
  ['للمراجعة', 'to review'],
  ['ناقص', 'missing'],
  ['ماكينة', 'machine'],
  ['ملاحظة تانية', 'more notes'],
  ['إيصال', 'receipt'],
];

// ───────────────────── ألوان تتأقلم مع الدارك مود ─────────────────────
bool _isDark(BuildContext c) => Theme.of(c).brightness == Brightness.dark;

Color _tintBg(
  BuildContext c,
  MaterialColor m, {
  bool soft = false,
  bool strong = false,
}) {
  if (_isDark(c)) return m.shade900.withAlpha(strong ? 210 : 140);
  return strong ? m.shade300 : (soft ? m.shade50 : m.shade100);
}

// "محتاج مراجعة": برتقالي هادي/مطفي بدل البرتقالي الصافي الفاقع (بيتستخدم في كل التطبيق)
const MaterialColor kReviewTone = MaterialColor(0xFFDE8E43, <int, Color>{
  50: Color(0xFFFFF5EC),
  100: Color(0xFFFCE6D0),
  200: Color(0xFFF7CFA6),
  300: Color(0xFFF0B67C),
  400: Color(0xFFE8A15C),
  500: Color(0xFFDE8E43),
  600: Color(0xFFC97A34),
  700: Color(0xFFAC6429),
  800: Color(0xFF8C5121),
  900: Color(0xFF6E3F1A),
});

Color _tintBorder(BuildContext c, MaterialColor m) =>
    _isDark(c) ? m.shade300 : m.shade800;
Color _tintFg(BuildContext c, MaterialColor m) =>
    _isDark(c) ? m.shade200 : m.shade900;
// لون أيقونة/نص/خط حالة (أخضر/أحمر/...) مقروء في الفاتح والدارك
Color _tone(BuildContext c, MaterialColor m) =>
    _isDark(c) ? m.shade300 : m.shade700;

// ───────── v115: مقاسات خط ثابتة (5 درجات) + 4 ألوان للمعنى ─────────
// كل الشاشات بتستعمل نفس الخمس مقاسات بدل 18 مقاس مختلف، ونفس الأربع ألوان للمعنى
// (بتعدّي على _tone/_tintBg فبتطلع مقروءة في الفاتح والدارك ومع كل البالتات).
const double kFsXs = 11; // ملاحظات صغيرة، تلميحات
const double kFsSm = 12.5; // نص ثانوي، chips
const double kFsMd = 14; // نص عادي، عناوين الكروت
const double kFsLg = 18; // أرقام مهمة، عناوين
const double kFsXl = 28; // الإجمالي الكبير
const MaterialColor kOk = Colors.green; // تمام
const MaterialColor kErr = Colors.red; // غلط / عجز
const MaterialColor kWarn = Colors.amber; // تنبيه
const MaterialColor kInfo = Colors.blue; // معلومة

// ───────────────────── الهيدر: اسم التطبيق + زراير اللغة والدارك ─────────────────────
class AppTitle extends StatelessWidget {
  const AppTitle({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const w.Text(
              kAppName,
              textDirection: TextDirection.ltr,
              style: TextStyle(
                fontSize: kFsLg,
                fontWeight: FontWeight.w800,
                height: 1.1,
                letterSpacing: 0.3,
              ),
            ),
            w.Text(
              kAppAuthor,
              textDirection: TextDirection.ltr,
              style: TextStyle(
                fontSize: kFsXs,
                height: 1.2,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ],
    );
  }
}

// على الشاشات العريضة: أيقونة منفصلة. على الصغيرة: بتتنقل لقايمة "المزيد" (بند "المظهر واللغة").
class HeaderButtons extends StatelessWidget {
  const HeaderButtons({super.key});

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.sizeOf(context).width < 400) return const SizedBox.shrink();
    final ar = AppSettings.of(context).isAr;
    return IconButton(
      tooltip: ar ? 'المظهر واللغة' : 'Theme & language',
      icon: Icon(_isDark(context) ? Icons.dark_mode : Icons.palette_outlined),
      onPressed: () => showAppearanceSheet(context),
    );
  }
}

void showAppearanceSheet(BuildContext context) {
  showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => const _AppearanceSheet(),
  );
}

class _AppearanceSheet extends StatelessWidget {
  const _AppearanceSheet();

  @override
  Widget build(BuildContext context) {
    final s = AppSettings.of(context);
    final ar = s.isAr;
    final cs = Theme.of(context).colorScheme;
    Widget label(String t) => Padding(
      padding: const EdgeInsets.fromLTRB(4, 14, 4, 8),
      child: w.Text(
        t,
        style: const TextStyle(fontWeight: FontWeight.bold, fontSize: kFsMd),
      ),
    );
    final order = [for (var i = 0; i < kSeeds.length; i++) i];
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            label(ar ? 'اللغة' : 'Language'),
            SegmentedButton<String>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment<String>(
                  value: 'sys',
                  label: w.Text(ar ? 'تلقائي' : 'Auto'),
                ),
                const ButtonSegment<String>(
                  value: 'ar',
                  label: w.Text('العربية'),
                ),
                const ButtonSegment<String>(
                  value: 'en',
                  label: w.Text('English'),
                ),
              ],
              selected: {s.langCode ?? 'sys'},
              onSelectionChanged: (v) =>
                  s.setLang(v.first == 'sys' ? null : v.first),
            ),
            label(ar ? 'المظهر' : 'Theme'),
            SegmentedButton<ThemeMode>(
              showSelectedIcon: false,
              segments: [
                ButtonSegment<ThemeMode>(
                  value: ThemeMode.system,
                  icon: const Icon(Icons.brightness_auto, size: 18),
                  label: w.Text(ar ? 'تلقائي' : 'Auto'),
                ),
                ButtonSegment<ThemeMode>(
                  value: ThemeMode.light,
                  icon: const Icon(Icons.light_mode, size: 18),
                  label: w.Text(ar ? 'فاتح' : 'Light'),
                ),
                ButtonSegment<ThemeMode>(
                  value: ThemeMode.dark,
                  icon: const Icon(Icons.dark_mode, size: 18),
                  label: w.Text(ar ? 'داكن' : 'Dark'),
                ),
              ],
              selected: {s.themeMode},
              onSelectionChanged: (v) => s.setMode(v.first),
            ),
            label(ar ? 'لون التطبيق' : 'Accent color'),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                for (final i in order)
                  Tooltip(
                    message: ar ? kSeedNamesAr[i] : kSeedNamesEn[i],
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: () => s.setSeed(i),
                      child: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [kPalDark[i].bg, kSeeds[i], kSeeds[i]],
                            stops: const [0.0, 0.5, 1.0],
                          ),
                          shape: BoxShape.circle,
                          border: Border.all(
                            color: s.seedIndex == i
                                ? cs.onSurface
                                : Colors.transparent,
                            width: 3,
                          ),
                        ),
                        child: s.seedIndex == i
                            ? Icon(
                                Icons.check,
                                color: kPalDark[i].onAcc,
                                size: 20,
                              )
                            : null,
                      ),
                    ),
                  ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: w.Text(
                ar
                    ? kSeedNamesAr[s.seedIndex]
                    : kSeedNamesEn[s.seedIndex],
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: kFsSm, color: cs.onSurfaceVariant),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ───────────────────── جداول الماكينات والوحدات ─────────────────────
class TerminalInfo {
  final int orderNum;
  final int excelRow;
  final String unitName;
  final bool
  spare; // ماكينة احتياطي: بتتحسب في إجمالي الوحدة ومبتتعدّش ناقصة لو مظهرتش
  const TerminalInfo(
    this.orderNum,
    this.excelRow,
    this.unitName, {
    this.spare = false,
  });
}

final Map<String, TerminalInfo> terminals = {
  "50335710": const TerminalInfo(1, 2, "أبيس"),
  "50335993": const TerminalInfo(2, 2, "أبيس"),
  "50335987": const TerminalInfo(3, 2, "أبيس"),
  "50325716": const TerminalInfo(4, 3, "برج العرب"), // برج العرب 1
  "50335998": const TerminalInfo(5, 3, "برج العرب"), // برج العرب 2
  "50335994": const TerminalInfo(6, 3, "برج العرب"), // برج العرب 3
  "50335711": const TerminalInfo(7, 3, "برج العرب"), // برج العرب 4
  "50382298": const TerminalInfo(8, 4, "المنتزه"), // المنتزه 1
  "50382315": const TerminalInfo(9, 4, "المنتزه"), // المنتزه 2
  "50383712": const TerminalInfo(10, 4, "المنتزه"), // المنتزه 3
  "50382306": const TerminalInfo(11, 5, "محرم بك"), // محرم بك 1
  "50382316": const TerminalInfo(12, 5, "محرم بك"), // محرم بك 2
  "50382308": const TerminalInfo(13, 6, "العجمي"), // العجمي 1
  "50383706": const TerminalInfo(14, 6, "العجمي"), // العجمي 2
  "50382300": const TerminalInfo(15, 7, "القباري"),
  "50383702": const TerminalInfo(16, 8, "مصطفى كامل"),
  "50382312": const TerminalInfo(17, 9, "مديرية الأمن"),
  "50383699": const TerminalInfo(18, 10, "ميناء الإسكندرية"),
  "50383700": const TerminalInfo(19, 11, "خدمات مصر"),
  // ───── ماكينات احتياطي (أرقامها بعد 19 عشان مبتتحسبش ناقصة) ─────
  "50325765": const TerminalInfo(20, 2, "أبيس", spare: true), // أبيس (احتياطي)
  "50322364": const TerminalInfo(
    21,
    3,
    "برج العرب",
    spare: true,
  ), // برج العرب (احتياطي 1)
  "50322361": const TerminalInfo(
    22,
    3,
    "برج العرب",
    spare: true,
  ), // برج العرب (احتياطي 2)
  "50382150": const TerminalInfo(
    23,
    4,
    "المنتزه",
    spare: true,
  ), // المنتزه (احتياطي)
  "50381092": const TerminalInfo(
    24,
    5,
    "محرم بك",
    spare: true,
  ), // محرم بك (احتياطي)
  "50381077": const TerminalInfo(
    25,
    6,
    "العجمي",
    spare: true,
  ), // العجمي (احتياطي)
};

final Map<int, String> numToTid = {
  1: "50335710",
  2: "50335993",
  3: "50335987",
  4: "50325716",
  5: "50335998",
  6: "50335994",
  7: "50335711",
  8: "50382298",
  9: "50382315",
  10: "50383712",
  11: "50382306",
  12: "50382316",
  13: "50382308",
  14: "50383706",
  15: "50382300",
  16: "50383702",
  17: "50382312",
  18: "50383699",
  19: "50383700",
  20: "50325765",
  21: "50322364",
  22: "50322361",
  23: "50382150",
  24: "50381092",
  25: "50381077",
};

final Map<String, String> tidFix = {
  "50336994": "50335994",
  "50336711": "50335711",
  "50336998": "50335998",
  "50302316": "50382316",
  "50382318": "50382315",
  "50330987": "50335987",
  "60382308": "50382308",
};

// (فاضي) المنتزه 3 = 50383712 ماكينة مستقلة
final Map<String, String> tidAlias = {};

final Map<String, int> merchantCodeMap = {
  "22": 2,
  "23": 3,
  "24": 4,
  "25": 5,
  "26": 6,
  "27": 7,
  "28": 8,
  "29": 9,
  "30": 10,
  "31": 11,
};

// Merchant ID للوحدة: 0011470 + كود الوحدة (22..31) + 084، مثال برج العرب 001147023084
String? merchantIdOfRow(int row) {
  for (final e in merchantCodeMap.entries) {
    if (e.value == row) return '0011470${e.key}084';
  }
  return null;
}

final List<MapEntry<List<String>, int>> nameHints = [
  MapEntry(["ABYSS", "ABIS"], 2),
  MapEntry(["BURJ", "BORG"], 3),
  MapEntry(["MONTZAH", "TOSUN"], 4),
  MapEntry(["MUHRAM", "MOHARAM"], 5),
  MapEntry(["AJAMI", "AGAMI"], 6),
  MapEntry(["KABBARY", "KABARY"], 7),
  MapEntry(["MUSTAFA", "KAMEL"], 8),
  MapEntry(["MODRYT", "MODERYT"], 9),
  MapEntry(["ALEXANDRIA PORT", "ESMAT"], 10),
  MapEntry(["EC ESC", "ELZREA", "ESC ALEX", "KHADAMAT"], 11),
];

final Map<int, String> rowNames = {
  2: "أبيس",
  3: "برج العرب",
  4: "المنتزه",
  5: "محرم بك",
  6: "العجمي",
  7: "القباري",
  8: "مصطفى كامل",
  9: "مديرية الأمن",
  10: "ميناء الإسكندرية",
  11: "خدمات مصر",
};

// ───────── ماكينات جديدة (TID مختلف) لوحدة موجودة: بتتعرف من الـ Merchant ID أو اسم الوحدة وبتتحفظ ─────────
const int kMainMachines =
    19; // الماكينات الأساسية: فحص الماكينات الناقصة عليها بس
const int kBaseMachines = 25; // الأساسي + الاحتياطي المكتوبين في الكود (الماكينات الجديدة بتاخد رقم بعدهم)
final Set<String> _extraTids = {};
String get _extraTermPath => '$baseDir/extra_terminals.json';

int get machineCount {
  var m = 0;
  for (final k in numToTid.keys) {
    if (k > m) m = k;
  }
  return m;
}

void loadExtraTerminals() {
  try {
    final m = readJsonSafe(_extraTermPath);
    if (m is! List) return;
    for (final e in m) {
      final tid = e['tid'].toString();
      final row = e['row'] as int;
      if (terminals.containsKey(tid) || !rowNames.containsKey(row)) continue;
      var order = (e['o'] as int?) ?? 0;
      if (order <= kBaseMachines || numToTid.containsKey(order))
        order = machineCount + 1;
      terminals[tid] = TerminalInfo(order, row, rowNames[row]!);
      numToTid[order] = tid;
      _extraTids.add(tid);
    }
  } catch (e) {
    _dbg('extra terminals load error: $e');
  }
}

void _saveExtraTerminals() {
  try {
    final list = [
      for (final tid in _extraTids)
        if (terminals[tid] != null)
          {
            'tid': tid,
            'row': terminals[tid]!.excelRow,
            'o': terminals[tid]!.orderNum,
          },
    ];
    writeJsonSafe(_extraTermPath, list);
  } catch (e) {
    _dbg('extra terminals save error: $e');
  }
}

// ماكينة جديدة مكتوبة على الإيصال ومش في القايمة: بنربطها بالوحدة (من الـ Merchant ID أو اسم الوحدة)
// ولو الوحدة مش معروفة منعملش حاجة (الإيصال بيروح للمراجعة زي الأول)
String? discoverTerminal(List<String> texts) {
  lastNearTidNote = null;
  if (autoLearnMachines) return _discoverTerminalLearn(texts); // v102 (مقفول افتراضياً)
  final row = findUnitExtraIn(texts);
  if (row == null || !rowNames.containsKey(row)) return null;
  final counts = <String, int>{};
  for (final t in texts) {
    final d = _tidLabeledRaw(t);
    if (d != null && RegExp(r'^50\d{6}$').hasMatch(d))
      counts[d] = (counts[d] ?? 0) + 1;
  }
  if (counts.isEmpty) return null;
  final best = counts.entries.reduce((a, b) => a.value >= b.value ? a : b);
  final tid = best.key;
  if (terminals.containsKey(tid)) return tid;
  if (_deletedTerms.containsKey(tid)) return null; // v102: ماكينة انت مسحتها متتسجلش تاني لوحدها
  if (texts.length >= 2 && best.value < 2)
    return null; // أكتر من قراءة: لازم الرقم يتكرر مرتين
  if (_nearTidGuard(tid)) return null; // v102: بفرق رقم واحد عن ماكينة معروفة → مراجعة
  final order = machineCount + 1;
  terminals[tid] = TerminalInfo(order, row, rowNames[row]!);
  numToTid[order] = tid;
  _extraTids.add(tid);
  _saveExtraTerminals();
  _dbg('NEW TERMINAL $tid -> ${rowNames[row]} (ماكينة $order)');
  return tid;
}

// ───────── الملفات الافتراضية: فولدر التطبيق + قالب الإكسيل (من الـ assets لو مش موجود) ─────────
// الماكينات المستبعدة من فحص الناقص (بتجمع بين ignore.txt والإعدادات المحفوظة من شاشة إدارة الماكينات)
Set<int> loadIgnoredMachines() {
  final out = <int>{};
  try {
    for (final m in RegExp(
      r'\d+',
    ).allMatches(File('$baseDir/ignore.txt').readAsStringSync())) {
      out.add(int.parse(m.group(0)!));
    }
  } catch (_) {}
  try {
    final v = _readCfg()['ignoredMachines'];
    if (v is List) {
      for (final e in v) {
        if (e is num) out.add(e.toInt());
      }
    }
  } catch (_) {}
  return out;
}

void saveIgnoredMachines(Set<int> s) {
  final l = s.toList()..sort();
  _saveCfgKey('ignoredMachines', l);
}

void loadTerminalOverrides() {
  try {
    final ov = _readCfg()['termOverrides'];
    if (ov is! Map) return;
    ov.forEach((k, v) {
      final tid = k.toString();
      if (v is! Map || !terminals.containsKey(tid)) return;
      final cur = terminals[tid]!;
      final row = (v['row'] as num?)?.toInt() ?? cur.excelRow;
      final spare = v['spare'] is bool ? v['spare'] as bool : cur.spare;
      if (!rowNames.containsKey(row)) return;
      terminals[tid] = TerminalInfo(
        cur.orderNum,
        row,
        rowNames[row]!,
        spare: spare,
      );
    });
  } catch (_) {}
}

void saveTerminalOverride(String tid, int row, bool spare) {
  final cur = terminals[tid];
  if (cur == null || !rowNames.containsKey(row)) return;
  terminals[tid] = TerminalInfo(
    cur.orderNum,
    row,
    rowNames[row]!,
    spare: spare,
  );
  try {
    final cfg = _readCfg();
    final ov = cfg['termOverrides'] is Map
        ? Map<String, dynamic>.from(cfg['termOverrides'] as Map)
        : <String, dynamic>{};
    ov[tid] = {'row': row, 'spare': spare};
    cfg['termOverrides'] = ov;
    _writeCfg(cfg);
  } catch (_) {}
  if (_extraTids.contains(tid)) _saveExtraTerminals();
}

int? addManualTerminal(String tid, int row, {bool spare = false}) {
  if (!RegExp(r'^\d{8}$').hasMatch(tid) ||
      terminals.containsKey(tid) ||
      !rowNames.containsKey(row))
    return null;
  final order = machineCount + 1;
  terminals[tid] = TerminalInfo(order, row, rowNames[row]!, spare: spare);
  numToTid[order] = tid;
  _extraTids.add(tid);
  _saveExtraTerminals();
  saveTerminalOverride(tid, row, spare);
  return order;
}

// ───────── v102: إدارة الماكينات — الحالة (نشطة/احتياطي/واقفة)، المسح والرجوع، تصدير واستيراد Excel ─────────
// الحالة: «واقفة» = نفس قايمة الماكينات المستبعدة القديمة (ignoredMachines + ignore.txt) من غير أي تغيير في الحفظ،
// و«احتياطي» = نفس علامة الاحتياطي القديمة (termOverrides). يعني أي حاجة اتحفظت قبل كده بتفضل زي ما هي.
final Map<String, Map<String, dynamic>> _deletedTerms =
    {}; // ماكينات اتمسحت: TID -> {o, row, spare, extra}
final Map<String, String> _learnedTids =
    {}; // ماكينات اتسجلت لوحدها والتعلّم التلقائي شغال: TID -> التاريخ
bool autoLearnMachines =
    false; // «تعلّم الماكينات الجديدة من الإيصالات تلقائياً» (مقفول افتراضياً)

Set<String> get deletedTerminalTids => _deletedTerms.keys.toSet();
Map<String, Map<String, dynamic>> get deletedTerminals =>
    Map.unmodifiable(_deletedTerms);
bool isLearnedTerminal(String tid) => _learnedTids.containsKey(tid);
bool isExtraTerminal(String tid) => _extraTids.contains(tid);

void _loadMachineMgrCfg() {
  try {
    final cfg = _readCfg();
    autoLearnMachines = cfg['autoLearnMachines'] == true;
    _deletedTerms.clear();
    final d = cfg['deletedTerms'];
    if (d is Map) {
      d.forEach((k, v) {
        if (v is Map) _deletedTerms[k.toString()] = Map<String, dynamic>.from(v);
      });
    }
    _learnedTids.clear();
    final l = cfg['learnedTids'];
    if (l is Map) {
      l.forEach((k, v) => _learnedTids[k.toString()] = v.toString());
    }
  } catch (_) {}
  // الماكينات الممسوحة: بتتشال من القايمة كل مرة التطبيق يحمّل الماكينات
  for (final tid in _deletedTerms.keys) {
    final t = terminals[tid];
    if (t == null) continue;
    terminals.remove(tid);
    if (numToTid[t.orderNum] == tid) numToTid.remove(t.orderNum);
    if (_extraTids.remove(tid)) _saveExtraTerminals();
  }
}

void _saveMachineMgrCfg() {
  try {
    final cfg = _readCfg();
    cfg['deletedTerms'] = _deletedTerms;
    cfg['learnedTids'] = _learnedTids;
    _writeCfg(cfg);
  } catch (_) {}
}

void setAutoLearnMachines(bool v) {
  autoLearnMachines = v;
  _saveCfgKey('autoLearnMachines', v);
}

void confirmLearnedTerminal(String tid) {
  if (_learnedTids.remove(tid) != null) _saveMachineMgrCfg();
}

// الماكينات الواقفة من ملف ignore.txt (مينفعش التطبيق يشيلها من الملف)
Set<int> ignoreFileMachines() {
  final out = <int>{};
  try {
    for (final m in RegExp(
      r'\d+',
    ).allMatches(File('$baseDir/ignore.txt').readAsStringSync())) {
      out.add(int.parse(m.group(0)!));
    }
  } catch (_) {}
  return out;
}

// 'active' | 'spare' | 'off' | 'deleted'
String machineStatus(String tid, Set<int> ignored) {
  final t = terminals[tid];
  if (t == null) return _deletedTerms.containsKey(tid) ? 'deleted' : '';
  if (ignored.contains(t.orderNum)) return 'off';
  return t.spare ? 'spare' : 'active';
}

String machineStatusAr(String st) => switch (st) {
  'active' => 'نشطة',
  'spare' => 'احتياطي',
  'off' => 'واقفة',
  'deleted' => 'ممسوحة',
  _ => st,
};

// بيغيّر الحالة بنفس طرق الحفظ القديمة: واقفة = قايمة المستبعدة، احتياطي/نشطة = علامة الاحتياطي
void setMachineStatus(String tid, String st) {
  final t = terminals[tid];
  if (t == null) return;
  final ign = loadIgnoredMachines();
  if (st == 'off') {
    ign.add(t.orderNum);
    saveIgnoredMachines(ign);
    return;
  }
  if (st != 'active' && st != 'spare') return;
  if (ign.remove(t.orderNum)) saveIgnoredMachines(ign);
  final spare = st == 'spare';
  if (t.spare != spare) saveTerminalOverride(tid, t.excelRow, spare);
}

// مسح ماكينة: بتتشال من القايمة، ومتتسجلش تاني لوحدها من الإيصالات، وترجع بزرار «رجّع»
bool deleteTerminal(String tid) {
  final t = terminals[tid];
  if (t == null) return false;
  final extra = _extraTids.contains(tid);
  _deletedTerms[tid] = {
    'o': t.orderNum,
    'row': t.excelRow,
    'spare': t.spare,
    'extra': extra,
  };
  terminals.remove(tid);
  if (numToTid[t.orderNum] == tid) numToTid.remove(t.orderNum);
  if (extra) {
    _extraTids.remove(tid);
    _saveExtraTerminals();
  }
  _learnedTids.remove(tid);
  // رقمها ميفضلش في قايمة الواقفة عشان ماكينة جديدة متاخدش الرقم ده وهي واقفة
  final ign = loadIgnoredMachines();
  if (ign.remove(t.orderNum)) saveIgnoredMachines(ign);
  _saveMachineMgrCfg();
  return true;
}

// رجوع ماكينة ممسوحة برقمها القديم (ولو الرقم اتاخد بتاخد رقم جديد في الآخر)
int? restoreTerminal(String tid) {
  final d = _deletedTerms[tid];
  if (d == null || terminals.containsKey(tid)) return null;
  var row = (d['row'] as num?)?.toInt() ?? 0;
  if (!rowNames.containsKey(row)) row = rowNames.keys.first;
  var order = (d['o'] as num?)?.toInt() ?? 0;
  if (order <= 0 || numToTid.containsKey(order)) order = machineCount + 1;
  terminals[tid] = TerminalInfo(
    order,
    row,
    rowNames[row]!,
    spare: d['spare'] == true,
  );
  numToTid[order] = tid;
  _deletedTerms.remove(tid);
  if (d['extra'] == true || order > kBaseMachines) {
    _extraTids.add(tid);
    _saveExtraTerminals();
  }
  _saveMachineMgrCfg();
  return order;
}

String machineUnitLabel(int row) => rowNames[row] ?? 'وحدة $row';

// ───────── ملف Excel للماكينات (تصدير / استيراد) — من غير أي مكتبة إكسيل ─────────
String get machinesXlsxPath => '$baseDir/A2R_Machines.xlsx';

String _mxUnesc(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&amp;', '&');

String _mxEsc(String s) =>
    s.replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('>', '&gt;');

String _mxColName(int n) {
  var s = '';
  while (n > 0) {
    final r = (n - 1) % 26;
    s = String.fromCharCode(65 + r) + s;
    n = (n - 1) ~/ 26;
  }
  return s;
}

Map<String, List<List<String>>> mxReadXlsx(List<int> bytes) {
  final arc = ZipDecoder().decodeBytes(bytes);
  String? text(String n) {
    for (final f in arc.files) {
      if (f.isFile && f.name == n) {
        return utf8.decode(f.content as List<int>, allowMalformed: true);
      }
    }
    return null;
  }

  final shared = <String>[];
  final ss = text('xl/sharedStrings.xml');
  if (ss != null) {
    for (final si in RegExp(
      r'<si\b[^>]*?(?:/>|>.*?</si>)',
      dotAll: true,
    ).allMatches(ss)) {
      final sb = StringBuffer();
      for (final tm in RegExp(
        r'<t\b[^>]*?>(.*?)</t>',
        dotAll: true,
      ).allMatches(si.group(0)!)) {
        sb.write(_mxUnesc(tm.group(1)!));
      }
      shared.add(sb.toString());
    }
  }
  final wb = text('xl/workbook.xml') ?? '';
  final rels = text('xl/_rels/workbook.xml.rels') ?? '';
  final relTarget = <String, String>{};
  for (final m in RegExp(r'<Relationship\b[^>]*>').allMatches(rels)) {
    final tag = m.group(0)!;
    final id = RegExp(r'\bId="([^"]+)"').firstMatch(tag)?.group(1);
    final tg = RegExp(r'\bTarget="([^"]+)"').firstMatch(tag)?.group(1);
    if (id != null && tg != null) {
      relTarget[id] = tg.startsWith('/') ? tg.substring(1) : 'xl/$tg';
    }
  }
  final out = <String, List<List<String>>>{};
  for (final sm in RegExp(r'<sheet\b[^>]*>').allMatches(wb)) {
    final tag = sm.group(0)!;
    final name = _mxUnesc(
      RegExp(r'\bname="([^"]*)"').firstMatch(tag)?.group(1) ?? '',
    );
    final rid = RegExp(r'\br:id="([^"]+)"').firstMatch(tag)?.group(1);
    final path = rid == null ? null : relTarget[rid];
    final xml = path == null ? null : text(path);
    if (xml == null || name.isEmpty) continue;
    final rows = <List<String>>[];
    for (final rm in RegExp(
      r'<row\b[^>]*?(?:/>|>.*?</row>)',
      dotAll: true,
    ).allMatches(xml)) {
      final row = <String>[];
      for (final cm in RegExp(
        r'<c\b[^>]*?(?:/>|>.*?</c>)',
        dotAll: true,
      ).allMatches(rm.group(0)!)) {
        final cell = cm.group(0)!;
        final open = RegExp(r'<c\b[^>]*?/?>').firstMatch(cell)!.group(0)!;
        final ref = RegExp(r'\br="([A-Z]+)\d+"').firstMatch(open)?.group(1);
        final ty = RegExp(r'\bt="([^"]*)"').firstMatch(open)?.group(1);
        var v = '';
        if (ty == 'inlineStr') {
          final sb = StringBuffer();
          for (final tm in RegExp(
            r'<t\b[^>]*?>(.*?)</t>',
            dotAll: true,
          ).allMatches(cell)) {
            sb.write(_mxUnesc(tm.group(1)!));
          }
          v = sb.toString();
        } else {
          final raw = RegExp(r'<v>(.*?)</v>', dotAll: true).firstMatch(cell);
          v = raw == null ? '' : _mxUnesc(raw.group(1)!);
          if (ty == 's') {
            final i = int.tryParse(v);
            v = (i != null && i >= 0 && i < shared.length) ? shared[i] : '';
          } else if (ty == null || ty == 'n') {
            final d = double.tryParse(v);
            if (d != null && d == d.roundToDouble() && d.abs() < 1e15) {
              v = d.toInt().toString();
            }
          }
        }
        if (ref != null) {
          final idx = _colNum(ref) - 1;
          while (row.length < idx) {
            row.add('');
          }
        }
        row.add(v.trim());
      }
      rows.add(row);
    }
    out[name] = rows;
  }
  return out;
}

// ملف xlsx بسيط (نصوص بس) من صفحات: اسم الصفحة -> صفوف
List<int> mxBuildXlsx(Map<String, List<List<String>>> sheets) {
  final arc = Archive();
  void add(String name, String content) {
    final b = utf8.encode(content);
    arc.addFile(ArchiveFile(name, b.length, b));
  }

  final names = sheets.keys.toList();
  add(
    '[Content_Types].xml',
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>'
        '${[for (var i = 1; i <= names.length; i++) '<Override PartName="/xl/worksheets/sheet$i.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>'].join()}'
        '</Types>',
  );
  add(
    '_rels/.rels',
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>',
  );
  add(
    'xl/workbook.xml',
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets>'
        '${[for (var i = 1; i <= names.length; i++) '<sheet name="${_mxEsc(names[i - 1]).replaceAll('"', '&quot;')}" sheetId="$i" r:id="rId$i"/>'].join()}'
        '</sheets></workbook>',
  );
  add(
    'xl/_rels/workbook.xml.rels',
    '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '${[for (var i = 1; i <= names.length; i++) '<Relationship Id="rId$i" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet$i.xml"/>'].join()}'
        '</Relationships>',
  );
  for (var i = 0; i < names.length; i++) {
    final rows = sheets[names[i]]!;
    final sb = StringBuffer(
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>',
    );
    for (var r = 0; r < rows.length; r++) {
      sb.write('<row r="${r + 1}">');
      for (var c = 0; c < rows[r].length; c++) {
        final v = rows[r][c];
        if (v.isEmpty) continue;
        sb.write(
          '<c r="${_mxColName(c + 1)}${r + 1}" t="inlineStr"><is><t xml:space="preserve">${_mxEsc(v)}</t></is></c>',
        );
      }
      sb.write('</row>');
    }
    sb.write('</sheetData></worksheet>');
    add('xl/worksheets/sheet${i + 1}.xml', sb.toString());
  }
  return ZipEncoder().encode(arc) ?? <int>[];
}

// صفحات ملف التصدير: Machines (كل الماكينات + الممسوحة) و Units (أرقام الوحدات) و README
Map<String, List<List<String>>> machinesExportSheets() {
  final ign = loadIgnoredMachines();
  final nums = numToTid.keys.toList()..sort();
  return {
    'Machines': [
      [
        'Order',
        'TID',
        'Unit_Row',
        'Unit_Name',
        'Merchant_ID',
        'Status',
        'Type',
      ],
      for (final n in nums)
        if (terminals[numToTid[n]] != null)
          [
            '$n',
            numToTid[n]!,
            '${terminals[numToTid[n]]!.excelRow}',
            terminals[numToTid[n]]!.unitName,
            merchantIdOfRow(terminals[numToTid[n]]!.excelRow) ?? '',
            machineStatus(numToTid[n]!, ign),
            _extraTids.contains(numToTid[n]) ? 'added' : 'built-in',
          ],
      for (final e in _deletedTerms.entries)
        [
          '${e.value['o'] ?? ''}',
          e.key,
          '${e.value['row'] ?? ''}',
          machineUnitLabel((e.value['row'] as num?)?.toInt() ?? 0),
          merchantIdOfRow((e.value['row'] as num?)?.toInt() ?? 0) ?? '',
          'deleted',
          e.value['extra'] == true ? 'added' : 'built-in',
        ],
    ],
    'Units': [
      ['Unit_Row', 'Unit_Name', 'Merchant_ID'],
      for (final e in rowNames.entries)
        ['${e.key}', e.value, merchantIdOfRow(e.key) ?? ''],
    ],
    'README': [
      [
        'Machines: TID = رقم الترمنل (8 أرقام) | Unit_Row = رقم الوحدة من صفحة Units (أو اكتب اسم الوحدة في Unit_Name) | Status = active (نشطة) أو spare (احتياطي) أو off (واقفة) أو deleted (ممسوحة)',
      ],
      [
        'الاستيراد بيعدّل الماكينات اللي في الملف بس. أي ماكينة مش مكتوبة في الملف بتفضل زي ما هي (مفيش مسح غير بكلمة deleted).',
      ],
      [
        'Order و Merchant_ID و Type للعلم بس: الاستيراد مش بيغيّر رقم الماكينة، والـ Merchant ID بيتحدد من الوحدة.',
      ],
    ],
  };
}

String? exportMachinesToExcel() {
  try {
    final bytes = mxBuildXlsx(machinesExportSheets());
    if (bytes.isEmpty) return null;
    final f = File(machinesXlsxPath);
    f.parent.createSync(recursive: true);
    f.writeAsBytesSync(bytes);
    return f.path;
  } catch (e) {
    _dbg('machines export error: $e');
    return null;
  }
}

class MachineImportOp {
  final String kind; // 'add' | 'update' | 'restore' | 'delete'
  final String tid;
  final int row;
  final String status;
  MachineImportOp(this.kind, this.tid, this.row, this.status);
}

class MachineImportPlan {
  final List<MachineImportOp> ops = [];
  final List<String> bad = [];
  final List<String> warn = []; // v103: تنبيهات اللصق (رقم قريب من ماكينة معروفة)
  int same = 0;
  int count(String k) => ops.where((o) => o.kind == k).length;
}

String? _mxStatus(String v) {
  final s = _normAr(v.trim().toLowerCase());
  if (s.isEmpty) return '';
  if (RegExp(r'^(active|on|نشطه|نشطة|شغاله|شغالة)$').hasMatch(s)) {
    return 'active';
  }
  if (RegExp(r'^(spare|احتياطي|احتياطى|yes)$').hasMatch(s)) return 'spare';
  if (RegExp(r'^(off|واقفه|واقفة|معطله|معطلة|موقوفه)$').hasMatch(s)) {
    return 'off';
  }
  if (RegExp(r'^(deleted|delete|ممسوحه|ممسوحة|امسح|مسح)$').hasMatch(s)) {
    return 'deleted';
  }
  return null;
}

int? _mxRowOf(String rowCell, String nameCell) {
  final r = int.tryParse(rowCell.trim());
  if (r != null && rowNames.containsKey(r)) return r;
  final n = _normAr(nameCell.trim());
  if (n.isEmpty) return null;
  for (final e in rowNames.entries) {
    if (_normAr(e.value) == n) return e.key;
  }
  return null;
}

// خطة الاستيراد (من غير ما يتغيّر أي حاجة): بتتعرض على المستخدم الأول
MachineImportPlan planMachinesImport(Map<String, List<List<String>>> sheets) {
  final p = MachineImportPlan();
  final ms = sheets['Machines'];
  if (ms == null || ms.length < 2) {
    p.bad.add('الملف مفيهوش صفحة Machines');
    return p;
  }
  String c(List<String> r, int i) => i < r.length ? r[i].trim() : '';
  final head = [for (final h in ms.first) h.trim().toLowerCase()];
  int col(String n, int d) {
    final i = head.indexOf(n.toLowerCase());
    return i >= 0 ? i : d;
  }

  final cTid = col('TID', 1),
      cRow = col('Unit_Row', 2),
      cName = col('Unit_Name', 3),
      cSt = col('Status', 5);
  final ign = loadIgnoredMachines();
  final seen = <String>{};
  for (var i = 1; i < ms.length; i++) {
    final r = ms[i];
    final line = i + 1;
    final rawTid = c(r, cTid).replaceAll(RegExp(r'\D'), '');
    if (rawTid.isEmpty && c(r, cRow).isEmpty && c(r, cName).isEmpty) continue;
    if (!RegExp(r'^\d{8}$').hasMatch(rawTid)) {
      p.bad.add('سطر $line: رقم الترمنل لازم يكون 8 أرقام');
      continue;
    }
    if (!seen.add(rawTid)) {
      p.bad.add('سطر $line: الترمنل $rawTid متكرر في الملف');
      continue;
    }
    final st = _mxStatus(c(r, cSt));
    if (st == null) {
      p.bad.add('سطر $line: الحالة "${c(r, cSt)}" مش مفهومة');
      continue;
    }
    final cur = terminals[rawTid];
    final row = _mxRowOf(c(r, cRow), c(r, cName));
    if (st == 'deleted') {
      if (cur == null) {
        p.same++;
      } else {
        p.ops.add(MachineImportOp('delete', rawTid, cur.excelRow, st));
      }
      continue;
    }
    if (row == null) {
      p.bad.add('سطر $line: الوحدة مش معروفة');
      continue;
    }
    if (cur != null) {
      final curSt = machineStatus(rawTid, ign);
      final newSt = st.isEmpty ? curSt : st;
      if (cur.excelRow == row && curSt == newSt) {
        p.same++;
      } else {
        p.ops.add(MachineImportOp('update', rawTid, row, newSt));
      }
    } else if (_deletedTerms.containsKey(rawTid)) {
      p.ops.add(
        MachineImportOp('restore', rawTid, row, st.isEmpty ? 'active' : st),
      );
    } else {
      p.ops.add(MachineImportOp('add', rawTid, row, st.isEmpty ? 'active' : st));
    }
  }
  return p;
}

String _mxOpLine(MachineImportOp o) {
  final u = machineUnitLabel(o.row);
  final st = machineStatusAr(o.status);
  return switch (o.kind) {
    'add' => '➕ ${o.tid} → $u ($st)',
    'restore' => '↩️ ${o.tid} → $u ($st)',
    'delete' => '🗑 ${o.tid} (${machineUnitLabel(o.row)})',
    _ => '✏️ ${o.tid} → $u ($st)',
  };
}

List<String> machinesImportLines(MachineImportPlan p) => [
  for (final o in p.ops) _mxOpLine(o),
];

// v103: لصق عمود كامل في «إدارة الماكينات» (زي النسخة العامة القديمة) — بيعمل خطة زي استيراد الإكسيل
// وبتتعرض الأول. قواعد POS2: الترمنل 8 أرقام، مفيش وحدات جديدة (الاسم أو الـ Merchant لازم يطابق وحدة موجودة)،
// مفيش تغيير رقم ماكينة موجودة، والرقم اللي بيفرق رقم واحد عن ماكينة معروفة بيطلع تنبيه.
int? _pasteRowOfMerchant(String v) {
  final d = v.replaceAll(RegExp(r'\D'), '').replaceFirst(RegExp(r'^0+'), '');
  if (d.isEmpty) return null;
  for (final r in rowNames.keys) {
    final m = merchantIdOfRow(r)?.replaceFirst(RegExp(r'^0+'), '');
    if (m != null && m == d) return r;
  }
  return null;
}

MachineImportPlan planMachinesPaste(String kind, int start, String text) {
  final p = MachineImportPlan();
  final lines = text.split(RegExp(r'\r?\n'));
  while (lines.isNotEmpty && lines.last.trim().isEmpty) {
    lines.removeLast();
  }
  final ign = loadIgnoredMachines();
  final seen = <String>{};
  var n = start - 1;
  for (final line in lines) {
    n++;
    final raw = line.trim();
    if (raw.isEmpty) continue;
    final cells = [for (final c in raw.split('\t')) c.trim()];
    final v = cells.first;
    if (v.isEmpty) continue;
    final curTid = numToTid[n];
    final cur = curTid == null ? null : terminals[curTid];
    if (kind == 'tid') {
      final tid = v.replaceAll(RegExp(r'\D'), '');
      if (!RegExp(r'^\d{8}$').hasMatch(tid)) {
        p.bad.add('ماكينة $n: «$v» — رقم الترمنل لازم يكون 8 أرقام');
        continue;
      }
      if (!seen.add(tid)) {
        p.bad.add('ماكينة $n: الترمنل $tid متكرر في اللصق');
        continue;
      }
      final unitCell = cells.length > 1 ? cells[1] : '';
      final row = unitCell.isEmpty ? null : _mxRowOf('', unitCell);
      if (unitCell.isNotEmpty && row == null) {
        p.bad.add(
          'ماكينة $n: الوحدة «$unitCell» مش موجودة في POS2 (POS2 مبيعملش وحدات جديدة)',
        );
        continue;
      }
      final have = terminals[tid];
      if (have != null) {
        if (have.orderNum != n) {
          p.bad.add(
            'ماكينة $n: الترمنل $tid موجود بالفعل كماكينة ${have.orderNum} (${have.unitName})',
          );
          continue;
        }
        if (row == null || row == have.excelRow) {
          p.same++;
        } else {
          p.ops.add(
            MachineImportOp('update', tid, row, machineStatus(tid, ign)),
          );
        }
        continue;
      }
      if (cur != null) {
        p.bad.add(
          'ماكينة $n رقمها $curTid بالفعل — POS2 مبيغيّرش رقم ماكينة موجودة (امسحها وضيف الجديدة)',
        );
        continue;
      }
      final near = nearKnownTid(tid);
      if (near != null) {
        final t = terminals[near]!;
        p.warn.add(
          '⚠️ $tid قريب من $near (${t.unitName} - ماكينة ${t.orderNum}) — اتأكد إن الرقم صح',
        );
      }
      if (_deletedTerms.containsKey(tid)) {
        final old = (_deletedTerms[tid]!['row'] as num?)?.toInt();
        final r = row ?? old;
        if (r == null || !rowNames.containsKey(r)) {
          p.bad.add('ماكينة $n: الوحدة مش معروفة');
          continue;
        }
        p.ops.add(MachineImportOp('restore', tid, r, 'active'));
        continue;
      }
      if (row == null) {
        p.bad.add(
          'ماكينة $n: $tid جديدة ومن غير وحدة — الصق Terminal ID واسم الوحدة جنب بعض',
        );
        continue;
      }
      p.ops.add(MachineImportOp('add', tid, row, 'active'));
      continue;
    }
    if (cur == null || curTid == null) {
      p.bad.add('ماكينة $n مش موجودة — ضيفها الأول بـ «لصق Terminal IDs»');
      continue;
    }
    final row = kind == 'merchant' ? _pasteRowOfMerchant(v) : _mxRowOf('', v);
    if (row == null) {
      p.bad.add(
        kind == 'merchant'
            ? 'ماكينة $n: Merchant «$v» مش تبع أي وحدة في POS2'
            : 'ماكينة $n: الوحدة «$v» مش موجودة في POS2 (POS2 مبيعملش وحدات جديدة)',
      );
      continue;
    }
    if (row == cur.excelRow) {
      p.same++;
    } else {
      p.ops.add(
        MachineImportOp('update', curTid, row, machineStatus(curTid, ign)),
      );
    }
  }
  return p;
}

void applyMachinesImport(MachineImportPlan p) {
  for (final o in p.ops) {
    switch (o.kind) {
      case 'delete':
        deleteTerminal(o.tid);
      case 'restore':
        restoreTerminal(o.tid);
        final t = terminals[o.tid];
        if (t != null && t.excelRow != o.row) {
          saveTerminalOverride(o.tid, o.row, t.spare);
        }
        setMachineStatus(o.tid, o.status);
      case 'add':
        if (addManualTerminal(o.tid, o.row, spare: o.status == 'spare') !=
            null) {
          if (o.status == 'off') setMachineStatus(o.tid, 'off');
        }
      default:
        final t = terminals[o.tid];
        if (t == null) break;
        if (t.excelRow != o.row) saveTerminalOverride(o.tid, o.row, t.spare);
        setMachineStatus(o.tid, o.status);
    }
  }
}

// ───────── التعلّم التلقائي (لما الزرار يكون شغال بس) ─────────
// ماكينة جديدة بتتسجل بس لو: وحدتها معروفة (Merchant ID / اسم)، ورقمها اتقرا واضح (ولو في أكتر من قراءة لازم يتكرر)،
// ومفيش قراءتين مختلفتين بنفس القوة، ومش ممسوحة قبل كده، ومش بفرق رقم واحد عن ماكينة معروفة
// (17 ماكينة من الـ 25 ليهم جار بفرق رقم واحد، فالحالة دي بتروح للمراجعة بدل ما تتسجل غلط).
// أي ماكينة اتسجلت كده بتطلع «🆕» في الملاحظات وفي إدارة الماكينات لحد ما تأكدها.
// v102: الماكينة المعروفة اللي الرقم ده بيفرق عنها في رقم واحد بس (نفس الطول، خانة واحدة مختلفة).
// بتشمل كل الماكينات اللي في القايمة (الأصلية + اللي اتضافت + الاحتياطي + الواقفة)، ومش بتشمل الممسوحة.
String? nearKnownTid(String tid) {
  for (final k in terminals.keys) {
    if (k.length != tid.length || k == tid) continue;
    var d = 0;
    for (var i = 0; i < k.length && d <= 1; i++) {
      if (k[i] != tid[i]) d++;
    }
    if (d == 1) return k;
  }
  return null;
}

// آخر تنبيه «رقم قريب من ماكينة معروفة» (بيتصفّر مع كل discoverTerminal وبيتاخد في analyzeLines)
String? lastNearTidNote;

// v102: الحماية دي شغالة دايماً (الزرار مقفول أو مفتوح): رقم بيفرق رقم واحد عن ماكينة معروفة
// ميتسجلش ماكينة جديدة، والإيصال بيروح للمراجعة بتنبيه
bool _nearTidGuard(String tid) {
  final k = nearKnownTid(tid);
  if (k == null) return false;
  final t = terminals[k]!;
  lastNearTidNote =
      '⚠️ رقم الماكينة على الإيصال $tid قريب من $k (${t.unitName} - ماكينة ${t.orderNum}) — راجع الماكينة';
  _dbg('NEAR TID $tid ~ $k: مش هتتسجل ماكينة جديدة');
  return true;
}

String? _discoverTerminalLearn(List<String> texts) {
  final row = findUnitExtraIn(texts);
  if (row == null || !rowNames.containsKey(row)) return null;
  final counts = <String, int>{};
  for (final t in texts) {
    final d = _tidLabeledRaw(t);
    if (d != null && RegExp(r'^\d{8}$').hasMatch(d) && !d.startsWith('00')) {
      counts[d] = (counts[d] ?? 0) + 1;
    }
  }
  if (counts.isEmpty) return null;
  final ranked = counts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));
  final tid = ranked.first.key;
  if (terminals.containsKey(tid)) return tid;
  if (ranked.length > 1 && ranked[0].value == ranked[1].value) return null;
  if (_deletedTerms.containsKey(tid)) return null;
  if (texts.length >= 2 && ranked.first.value < 2) return null;
  if (_nearTidGuard(tid)) return null; // فرق رقم واحد عن ماكينة معروفة → مراجعة
  final order = machineCount + 1;
  terminals[tid] = TerminalInfo(order, row, rowNames[row]!);
  numToTid[order] = tid;
  _extraTids.add(tid);
  _saveExtraTerminals();
  final now = DateTime.now();
  _learnedTids[tid] =
      '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
  _saveMachineMgrCfg();
  _dbg('LEARNED TERMINAL $tid -> ${rowNames[row]} (ماكينة $order)');
  return tid;
}

Future<void> prepareDefaultFiles() async {
  try {
    if (await Permission.manageExternalStorage.isGranted) {
      migrateOldBaseDir(); // v102: نسخ فولدر all القديم لـ A2R@POS مرة واحدة
      await ensureDefaultFiles();
    }
  } catch (_) {}
  loadExtraTerminals();
  loadTerminalOverrides();
  _loadMachineMgrCfg(); // v102: الماكينات الممسوحة + زرار التعلّم التلقائي
}

// ───────── v102: نقل فولدر التطبيق من all لـ A2R@POS (نسخ مرة واحدة، من غير مسح) ─────────
// - بيشتغل لو A2R@POS مفيهوش .app_cfg.json ولا علامة النسخ، والفولدر القديم فيه ملفات التطبيق.
// - بينسخ كل حاجة (الإعدادات، ignore.txt، extra_terminals.json، القوالب، output، الصور، الكاش)
//   ما عدا الفولدرات المؤقتة .tmp و .tmp_m. أي ملف موجود في A2R@POS مبيتكتبش عليه.
// - فولدر all القديم مبيتلمسش. أي مسار محفوظ في الإعدادات بيبدأ بـ all بيتغير لـ A2R@POS.
const String _migratedMark = '.migrated_from_all';
bool _migrationDone = false;

bool _isOldAppDir(String dir) {
  for (final n in const [
    '.app_cfg.json',
    'ignore.txt',
    'extra_terminals.json',
    'output',
    'raw_images',
  ]) {
    if (FileSystemEntity.typeSync('$dir/$n') != FileSystemEntityType.notFound) {
      return true;
    }
  }
  try {
    for (final e in Directory(dir).listSync().whereType<File>()) {
      final n = baseName(e.path).toLowerCase();
      if (n.endsWith('.xlsx') && n.contains('00')) return true;
    }
  } catch (_) {}
  return false;
}

// بيغيّر أي مسار بيبدأ بالفولدر القديم (بالظبط أو بعده /) للفولدر الجديد. باقي المسارات زي ما هي.
dynamic rebaseOldPaths(dynamic v, String from, String to) {
  if (v is String) {
    if (v == from) return to;
    if (v.startsWith('$from/')) return to + v.substring(from.length);
    return v;
  }
  if (v is List) return [for (final e in v) rebaseOldPaths(e, from, to)];
  if (v is Map) {
    return <String, dynamic>{
      for (final e in v.entries) e.key.toString(): rebaseOldPaths(e.value, from, to),
    };
  }
  return v;
}

int _copyTreeNoOverwrite(Directory src, String dst) {
  var n = 0;
  Directory(dst).createSync(recursive: true);
  for (final e in src.listSync(followLinks: false)) {
    final name = baseName(e.path);
    final target = '$dst/$name';
    if (e is Directory) {
      if (name == '.tmp' || name == '.tmp_m') continue; // مؤقت
      n += _copyTreeNoOverwrite(e, target);
    } else if (e is File) {
      if (FileSystemEntity.typeSync(target) != FileSystemEntityType.notFound) {
        continue; // موجود في الجديد: منكتبش عليه
      }
      try {
        e.copySync(target);
        n++;
      } catch (err) {
        _dbg('migrate copy error $target: $err');
      }
    }
  }
  return n;
}

// بترجع عدد الملفات اللي اتنسخت (أو -1 لو مكانش في نسخ)
int migrateOldBaseDir({String? from, String? to}) {
  final src = from ?? oldBaseDir;
  final dst = to ?? baseDir;
  if (from == null && to == null) {
    if (_migrationDone) return -1;
    _migrationDone = true;
  }
  try {
    if (src == dst) return -1;
    if (File('$dst/$_migratedMark').existsSync()) return -1;
    if (File('$dst/.app_cfg.json').existsSync()) return -1;
    if (!Directory(src).existsSync() || !_isOldAppDir(src)) return -1;
    final n = _copyTreeNoOverwrite(Directory(src), dst);
    // الإعدادات: المسارات اللي جوه الفولدر القديم تبقى جوه الجديد
    final cf = File('$dst/.app_cfg.json');
    if (cf.existsSync()) {
      try {
        final m = jsonDecode(cf.readAsStringSync());
        if (m is Map) {
          cf.writeAsStringSync(jsonEncode(rebaseOldPaths(m, src, dst)));
        }
      } catch (err) {
        _dbg('migrate cfg error: $err');
      }
    }
    File('$dst/$_migratedMark').writeAsStringSync(
      'copied $n files from $src at ${DateTime.now().toIso8601String()}\n',
    );
    _dbg('MIGRATED $n files: $src -> $dst');
    return n;
  } catch (e) {
    _dbg('migrate error: $e');
    return -1;
  }
}

Future<void> ensureDefaultFiles() async {
  try {
    Directory(baseDir).createSync(recursive: true);
    var has = false;
    for (final e in Directory(baseDir).listSync().whereType<File>()) {
      final n = baseName(e.path);
      if (n.toLowerCase().endsWith('.xlsx') &&
          n.contains('00') &&
          !n.startsWith('~') &&
          !n.startsWith('.')) {
        has = true;
        break;
      }
    }
    if (!has) {
      try {
        final d = await rootBundle.load('assets/template.xlsx');
        File('$baseDir/الاسكندريه 00.xlsx')
            .writeAsBytesSync(d.buffer.asUint8List());
      } catch (_) {}
    }
  } catch (e) {
    _dbg('default files error: $e');
  }
}

// ───────────────────── خوارزميات الاستخراج (منقولة من نسخة البايثون) ─────────────────────
final List<RegExp> _markers = [
  RegExp(r'TERMINAL', caseSensitive: false),
  RegExp(r'GRAND|TOTALS?', caseSensitive: false),
  RegExp(r'NATIONAL\s*BANK|\bNBE\b', caseSensitive: false),
  RegExp(r'BATCH', caseSensitive: false),
  RegExp(r'MERCHANT', caseSensitive: false),
  RegExp(r'SUCCESSF|CLOSED', caseSensitive: false),
  RegExp(r'\bVISA\b|MASTER|MEZZA|MEEZA|MEEZ', caseSensitive: false),
  RegExp(r'THANK\s*YOU', caseSensitive: false),
  RegExp(r'NET\s*AMOUNT', caseSensitive: false),
  RegExp(r'\bSALE\b', caseSensitive: false),
];

int receiptScore(String text) => _markers.where((r) => r.hasMatch(text)).length;

// سطر نص مع مكانه في الصورة
class OcrLine {
  final String text;
  final double left, right, top, bottom;
  OcrLine(this.text, this.left, this.right, this.top, this.bottom);
  double get cy => (top + bottom) / 2;
  double get h => bottom - top;
}

List<OcrLine> toLines(RecognizedText res) {
  final out = <OcrLine>[];
  for (final b in res.blocks) {
    for (final l in b.lines) {
      final t = l.text.trim();
      if (t.isEmpty) continue;
      final r = l.boundingBox;
      out.add(OcrLine(t, r.left, r.right, r.top, r.bottom));
    }
  }
  return out;
}

// يرتب النص صفوف (الاسم يمين والرقم جنبه في نفس السطر) زي Tesseract بالظبط
String rowsText(List<OcrLine> lines) {
  final ls = [...lines]..sort((a, b) => a.cy.compareTo(b.cy));
  final rows = <List<OcrLine>>[];
  for (final l in ls) {
    if (rows.isNotEmpty) {
      final last = rows.last;
      final cy = last.map((e) => e.cy).reduce((a, b) => a + b) / last.length;
      final h = last.map((e) => e.h).reduce((a, b) => a + b) / last.length;
      if ((l.cy - cy).abs() < h * 0.6) {
        last.add(l);
        continue;
      }
    }
    rows.add([l]);
  }
  final sb = StringBuffer();
  for (final r in rows) {
    r.sort((a, b) => a.left.compareTo(b.left));
    sb.writeln(r.map((e) => e.text).join('  '));
  }
  return sb.toString();
}

String readingText(List<OcrLine> lines) => lines.map((e) => e.text).join('\n');

// صورة فيها أكتر من إيصال جنب بعض -> نقسمها لأعمدة
List<List<OcrLine>> splitColumns(List<OcrLine> lines) {
  if (lines.length < 8) return [lines];
  final minL = lines.map((e) => e.left).reduce(math.min);
  final maxR = lines.map((e) => e.right).reduce(math.max);
  final w = maxR - minL;
  if (w <= 0) return [lines];
  final sorted = [...lines]..sort((a, b) => a.left.compareTo(b.left));
  for (final tolFrac in const [0.03, 0.02, 0.01]) {
    final groups = <List<OcrLine>>[];
    var curRight = -1e9;
    for (final l in sorted) {
      if (groups.isEmpty || l.left - curRight > w * tolFrac) {
        groups.add([l]);
        curRight = l.right;
      } else {
        groups.last.add(l);
        curRight = math.max(curRight, l.right);
      }
    }
    final big = groups.where((g) {
      final gl = g.map((e) => e.left).reduce(math.min);
      final gr = g.map((e) => e.right).reduce(math.max);
      return gr - gl >= w * 0.12 && g.length >= 6;
    }).toList();
    if (big.length >= 2 &&
        big.length <= 4 &&
        big.every((g) => receiptScore(readingText(g)) >= 3)) {
      return big;
    }
  }
  return [lines];
}

// v97: صورة فيها إيصالين باتش (أو أكتر) جنب بعض، بس شريط A2R اللي تحتهم (الاسم | الوحدة + التاريخ)
// بيعدّي على العمودين فبيلزقهم في عمود واحد، فكان بيتقرا باتش واحد بس.
// هنا بنقسم عند الفاصل الرأسي اللي أقل سطور بتعدّي عليه، والسطور المعدّية (الشريط) بتتشال من الإيصالات.
// بيشتغل بس لو الصورة فيها علامتين باتش على الأقل (BATCH CLOSED / BATCH NO / GRAND مرتين)،
// فصورة الإيصال الواحد عمرها ما بتدخل هنا ونتيجتها زي الأول بالظبط.
bool _twoBatchMarks(String t) {
  int c(String p) => RegExp(p, caseSensitive: false).allMatches(t).length;
  return c(r'BATCH\s*C\s*L') >= 2 ||
      c(r'BATCH\s*N\s*[O0]') >= 2 ||
      c(r'GRAND') >= 2;
}

bool _slipSide(List<OcrLine> g, double w) {
  if (g.length < 6) return false;
  final gl = g.map((e) => e.left).reduce(math.min);
  final gr = g.map((e) => e.right).reduce(math.max);
  if (gr - gl < w * 0.12) return false;
  final t = readingText(g);
  return receiptScore(t) >= 3 &&
      RegExp(r'BATCH|GRAND|SUCCESSF', caseSensitive: false).hasMatch(t) &&
      amountsIn(t).isNotEmpty;
}

List<List<OcrLine>>? splitBridged(List<OcrLine> lines, [int depth = 0]) {
  if (lines.length < 12) return null;
  final minL = lines.map((e) => e.left).reduce(math.min);
  final maxR = lines.map((e) => e.right).reduce(math.max);
  final w = maxR - minL;
  if (w <= 0) return null;
  final lo = minL + w * 0.2, hi = minL + w * 0.8;
  final xs = <double>{};
  for (final l in lines) {
    for (final x in [l.right + 0.5, l.left - 0.5]) {
      if (x > lo && x < hi) xs.add(x);
    }
  }
  int? bestCross;
  var bestBal = -1;
  double? bestX;
  for (final x in xs) {
    var nl = 0, nr = 0, nc = 0;
    for (final l in lines) {
      if (l.right <= x) {
        nl++;
      } else if (l.left >= x) {
        nr++;
      } else {
        nc++;
      }
    }
    if (nl < 6 || nr < 6) continue;
    final bal = math.min(nl, nr);
    if (bestCross == null || nc < bestCross || (nc == bestCross && bal > bestBal)) {
      bestCross = nc;
      bestBal = bal;
      bestX = x;
    }
  }
  if (bestX == null || bestCross == null) return null;
  if (bestCross > math.max(3, (lines.length * 0.08).floor())) return null;
  final left = [for (final l in lines) if (l.right <= bestX) l];
  final right = [for (final l in lines) if (l.left >= bestX) l];
  if (!_slipSide(left, w) || !_slipSide(right, w)) return null;
  final out = <List<OcrLine>>[];
  for (final side in [left, right]) {
    final sub = (depth < 2 && _twoBatchMarks(readingText(side)))
        ? splitBridged(side, depth + 1)
        : null;
    out.addAll(sub ?? [side]);
  }
  return out.length <= 4 ? out : null;
}

String _bnoShort(String? b) {
  if (b == null) return '؟';
  final t = b.replaceFirst(RegExp(r'^0+(?=\d)'), '');
  return t.isEmpty ? b : t;
}

// ───────────── المبالغ ─────────────
final RegExp _amountRe = RegExp(
  r"(?<![\d,.])(\d{1,3}(?:,\d{3})*|\d+)[., ](\d{2})(?!\d)",
);
final RegExp _brandRe = RegExp(
  r"\b(VISA|MASTER(?:CARD)?|MEZZA|MEEZA|MEZA|MEZZ4|MEZZ)\b",
  caseSensitive: false,
);

List<double> amountsIn(String rawText) {
  final text = rawText.replaceAllMapped(
    RegExp(r'\bB(\d{2,3}[.,]\d{2})\b'),
    (m) => '8${m.group(1)}',
  );
  final out = <double>[];
  for (final m in _amountRe.allMatches(text)) {
    final v = double.tryParse(
      "${m.group(1)!.replaceAll(',', '')}.${m.group(2)!}",
    );
    if (v != null && v >= 0.5 && v <= 5000000) out.add(round2(v));
  }
  return out;
}

MapEntry<T, int>? mostCommon<T>(List<T> vals) {
  if (vals.isEmpty) return null;
  final counts = <T, int>{};
  for (final v in vals) {
    counts[v] = (counts[v] ?? 0) + 1;
  }
  MapEntry<T, int>? best;
  for (final e in counts.entries) {
    if (best == null || e.value > best.value) best = e;
  }
  return best;
}

// عدد المعاملات: مجموع (عدد كل كارت) = (عدد GRAND TOTALS)
bool _countsAgreeOne(String raw) {
  final paren = RegExp(r'\(\s*([0-9OoIl|]{1,5})\s*\)');
  final gm = RegExp(r'GRAND|TOTALS', caseSensitive: false).firstMatch(raw);
  if (gm == null) return false;
  final pre = raw.substring(0, gm.start);
  final bms = _brandRe.allMatches(pre).toList();
  if (bms.length < 2) return false;
  var sum = 0;
  for (var i = 0; i < bms.length; i++) {
    final end = i + 1 < bms.length ? bms[i + 1].start : pre.length;
    final nums = <int>[];
    for (final m in paren.allMatches(pre.substring(bms[i].end, end))) {
      final v = _txnNum(m.group(1)!);
      if (v != null) nums.add(v);
    }
    final mc = mostCommon(nums);
    if (mc == null) return false;
    sum += mc.key;
  }
  final gp = paren.firstMatch(raw.substring(gm.start));
  final gv = gp == null ? null : _txnNum(gp.group(1)!);
  return gv != null && sum == gv;
}

// هل في توليفة (قراءة واحدة من كل كارت) مجموعها = g ؟
bool _comboHits(List<List<double>> secs, double g) {
  if (secs.length < 2 || secs.any((s) => s.isEmpty)) return false;
  final target = (g * 100).round();
  var hit = false;
  void go(int i, int sum) {
    if (hit) return;
    if (i == secs.length) {
      if (sum == target) hit = true;
      return;
    }
    for (final v in secs[i].take(4)) {
      go(i + 1, sum + (v * 100).round());
    }
  }

  go(0, 0);
  return hit;
}

class Parsed {
  final List<double> grand;
  final double? bsum;
  final List<double> bvals;
  final List<List<double>> secs; // كل القراءات المختلفة لكل كارت
  final bool countsOk;
  Parsed(
    this.grand,
    this.bsum,
    this.bvals, {
    this.secs = const [],
    this.countsOk = false,
  });
}

Parsed parseReceipt(String txt) {
  final t = txt
      .split(RegExp(r"THANK\s*YOU|Hotline|App\s*Version", caseSensitive: false))
      .first;
  final gm = RegExp(r"GRAND|TOTALS", caseSensitive: false).firstMatch(t);
  var pre = gm != null ? t.substring(0, gm.start) : t;
  final post = gm != null ? t.substring(gm.start) : "";

  final bms = _brandRe.allMatches(pre).toList();
  final sections = <String>[];
  if (bms.isNotEmpty) {
    for (var i = 0; i < bms.length; i++) {
      final end = i + 1 < bms.length ? bms[i + 1].start : pre.length;
      sections.add(pre.substring(bms[i].end, end));
    }
  } else {
    final sm = RegExp(
      r"SUCCESSFULL?Y|CLOSED",
      caseSensitive: false,
    ).firstMatch(pre);
    if (sm != null) pre = pre.substring(sm.end);
    sections.add(pre);
  }

  final bvals = <double>[];
  final secs = <List<double>>[];
  for (final sec in sections) {
    final am = amountsIn(sec);
    secs.add(am.toSet().toList());
    final mc = mostCommon(am);
    if (mc != null) bvals.add(mc.key);
  }
  final grand = amountsIn(post);
  final bsum = bvals.isNotEmpty ? round2(bvals.reduce((a, b) => a + b)) : null;
  return Parsed(grand, bsum, bvals, secs: secs, countsOk: _countsAgreeOne(t));
}

// المبالغ المقترحة للإيصال. الأولوية للجزء التحتاني (قسم GRAND TOTALS) لأن الإجمالي الصح فيه، ومن غير باقي الأرقام.
// لو القسم ده ما اتقراش خالص (علامات/تلف): نرجع لمجموع الكروت وإجماليات الكروت بس.
List<double> candidateAmounts(List<String> texts) {
  final grandScore = <double, int>{};
  final otherScore = <double, double>{};
  for (final t in texts) {
    final pr = parseReceipt(t);
    for (final g in pr.grand) {
      if (g >= 0.5) grandScore[g] = (grandScore[g] ?? 0) + 1;
    }
    final b = pr.bsum;
    if (b != null && b > 0)
      otherScore[round2(b)] = (otherScore[round2(b)] ?? 0) + 3;
    for (final v in pr.bvals) {
      if (v >= 0.5) otherScore[v] = (otherScore[v] ?? 0) + 1;
    }
  }
  if (grandScore.isNotEmpty) {
    final ks = grandScore.keys.toList()
      ..sort((a, b) => grandScore[b]!.compareTo(grandScore[a]!));
    return ks.take(3).toList();
  }
  final ks = otherScore.keys.toList()
    ..sort((a, b) => otherScore[b]!.compareTo(otherScore[a]!));
  return ks.take(4).toList();
}

// دمج مقترحات القراءتين: اللي ظهر في الاتنين الأول
List<double> mergeCands(List<double> a, List<double> b) {
  bool has(List<double> l, double v) => l.any((x) => (x - v).abs() < 0.005);
  final out = <double>[];
  for (final v in a) {
    if (has(b, v)) out.add(v);
  }
  for (final v in [...a, ...b]) {
    if (!has(out, v)) out.add(v);
  }
  return out.take(4).toList();
}

class Decision {
  final double val;
  final bool ok;
  Decision(this.val, this.ok);
}

Decision decide(List<Parsed> results) {
  // 1) تطابق تام بين مجموع الكروت و GRAND TOTALS
  for (final r in results) {
    final b = r.bsum;
    if (b != null && b > 0 && r.grand.any((g) => (g - b).abs() < 0.005)) {
      return Decision(b, true);
    }
  }
  // 1.5) إجمالي GRAND اتقرا مرتين بنفس القيمة (في نفس القراءة): هو الأقوى.
  // بنتجاهل القراءة اللي المبالغ فيها جاية بعد GRAND (ترتيب القراءة الخام) لأنها بتخلط مبالغ الكروت مع الإجمالي،
  // وبنستبعد أي رقم هو نفسه مبلغ كارت.
  final cardVals = <double>{};
  for (final r in results) {
    for (final s in r.secs) {
      cardVals.addAll(s);
    }
  }
  final gc = <double, int>{};
  for (final r in results) {
    if (r.secs.every((s) => s.isEmpty)) continue;
    final loc = <double, int>{};
    for (final g in r.grand) {
      loc[g] = (loc[g] ?? 0) + 1;
    }
    loc.forEach((k, v) {
      if (cardVals.contains(k)) return;
      if (v > (gc[k] ?? 0)) gc[k] = v;
    });
  }
  final strongC = [
    for (final e in gc.entries)
      if (e.value >= 2) e.key,
  ]..sort((x, y) => gc[y]!.compareTo(gc[x]!));
  for (final g in strongC) {
    for (final r in results) {
      if (r.countsOk || _comboHits(r.secs, g)) return Decision(g, true);
    }
  }
  if (strongC.length == 1) {
    return Decision(
      strongC.first,
      false,
    ); // مش مؤكد، بس ده أقوى مرشح (ومش مجموع الكروت)
  }
  // 2) فرق رقم واحد (بس لما مفيش إجمالي متكرر)
  for (final r in results) {
    final b = r.bsum;
    if (b != null && b > 0 && r.bvals.length >= 2) {
      for (final g in r.grand) {
        final sa = g.toStringAsFixed(2), sb = b.toStringAsFixed(2);
        if (sa.length == sb.length) {
          var diff = 0;
          for (var i = 0; i < sa.length; i++) {
            if (sa[i] != sb[i]) diff++;
          }
          if (diff == 1) return Decision(b, true);
        }
      }
    }
  }
  // 3) إجمالي مكرر
  for (final r in results) {
    final c = mostCommon(r.grand);
    if (c != null && c.value >= 2 && r.bsum == null)
      return Decision(c.key, false);
  }
  // 4) تصويت
  final pool = <double>[];
  for (final r in results) {
    pool.addAll(r.grand);
    final b = r.bsum;
    if (b != null && b > 0) pool.add(b);
  }
  final c = mostCommon(pool);
  if (c != null) return Decision(c.key, false);
  return Decision(0.0, false);
}

class PieceResult {
  final List<String> texts;
  final double val;
  final bool ok;
  PieceResult(this.texts, this.val, this.ok);
}

// إيصال دفع (RRN / رقم كارت مخفي / Approved ...) ولا باتش كلوز / ملخص / ري برنت؟
String classifyReceipt(String text) {
  final up = text.toUpperCase();
  final payRes = <RegExp>[
    RegExp(r'R{1,2}N\W{0,3}\d{9,}'),
    RegExp(r'\d{4,6}\W{0,2}\*{3,}\W{0,2}\d{4}'),
    RegExp(r'APPROVED'),
    RegExp(r'AUTH\W{0,3}\d{6}'),
    RegExp(r'I\s*AUTHORI[SZ]E'),
    RegExp(r'MERCHANT\s*COPY'),
    RegExp(r'CLESS|CHIP\s*ONLINE'),
  ];
  final batchRes = <RegExp>[
    RegExp(r'BATCH\s*CLOS'),
    RegExp(r'SUCCESSF'),
    RegExp(r'GRAND\s*TOTAL'),
    RegExp(r'TOTAL\s*NET'),
    RegExp(r'THANK\s*YOU'),
    RegExp(r'NBE\s*NETWORK'),
    RegExp(r'HOTLINE'),
  ];
  final pay = payRes.where((r) => r.hasMatch(up)).length;
  final batch = batchRes.where((r) => r.hasMatch(up)).length;
  if (pay >= 2 && batch < 2) return 'payment';
  if (batch >= 1) return 'batch';
  return 'other';
}

// صورة إيصالات دفع واضحة (كارت مخفي + RRN + Approved + Merchant Copy ...) ومفيهاش أي علامة باتش/ملخص/إعادة طباعة.
// دي مش باتش ومش محتاجة مراجعة، فبتتستبعد تلقائي (حتى لو متصورة مع إيصالين أو ورقة تانية مش من البنك زي إيصال تأمين).
// أي علامة باتش في الصورة = ما بنستبعدهاش لوحدنا وبتروح للمراجعة زي الأول.
bool isPaymentPhoto(String text) {
  final up = text.toUpperCase();
  if (RegExp(
    r'BATCH\s*CLOS|SUCCESSF|GRAND\s*TOTAL|TOTAL\s*NET|THANK\s*YOU|NBE\s*NETWORK|HOTLINE|REPRINT|SUMMARY|DUPLICATE|SETTLEMENT',
  ).hasMatch(up)) {
    return false;
  }
  final marks = <RegExp>[
    RegExp(r'R{1,2}N\W{0,3}\d{9,}'),
    RegExp(r'\d{4,6}\W{0,2}\*{3,}\W{0,2}\d{4}'),
    RegExp(r'APPROVED'),
    RegExp(r'AUTH\W{0,3}\d{6}'),
    RegExp(r'I\s*AUTHORI[SZ]E'),
    RegExp(r'MERCHANT\s*COPY'),
    RegExp(r'CLESS|CHIP\s*ONLINE'),
    RegExp(r'NO\s*PIN|PLEASE\s*SIGN'),
  ];
  return marks.where((r) => r.hasMatch(up)).length >= 4;
}

// v96: صورة من فولدر الواتساب بتدخل البرنامج كباتش بس لو فيها علامة بنك أكيدة. أي صورة تانية
// (شات، فاتورة محل، إعلان فيه TOTAL و SALE ...) بتتشال خالص: مش في النتايج ولا المراجعة ولا بتتنسخ ولا بتتعد.
// الإيصال الحقيقي اللي مقروء وحش (فيه كلمة بنك واحدة على الأقل + علامة تانية) بيفضل يدخل المراجعة زي الأول.
bool looksLikeBankDoc(String text) {
  final up = text.toUpperCase();
  if (findTerminalIn([text]) != null) return true;
  if (_hasBatchClosedText(text)) return true;
  if (RegExp(r'REPRINT|SUMMARY|DUPLICATE|SETTLEMENT').hasMatch(up)) return true;
  final score = receiptScore(text);
  if (score >= 3) return true;
  final bankWord = RegExp(
    r'TERMINAL|NATIONAL\s*BANK|\bNBE\b|BATCH|MERCHANT|SUCCESSF',
  ).hasMatch(up);
  // THANK YOU / GRAND TOTAL لوحدهم بيظهروا في فواتير وإعلانات، فلازم معاهم كلمة بنك
  return bankWord && (score >= 2 || classifyReceipt(text) == 'batch');
}

// لو GRAND TOTAL = مجموع إجماليات الكروت (حتى لو أسماء الكروت اتقرت غلط): نرجّعه مؤكد.
double? sumClosure(List<String> texts) {
  final cnt = <double, int>{};
  for (final t in texts) {
    final tt = t
        .split(
          RegExp(r'THANK\s*YOU|Hotline|App\s*Version', caseSensitive: false),
        )
        .first;
    final local = <double, int>{};
    for (final a in amountsIn(tt)) {
      local[a] = (local[a] ?? 0) + 1;
    }
    local.forEach((k, v) {
      if (v > (cnt[k] ?? 0)) cnt[k] = v;
    });
  }
  final c = cnt.entries.where((e) => e.value >= 2).map((e) => e.key).toList()
    ..sort();
  if (c.length < 3 || c.length > 14) return null;
  for (var gi = c.length - 1; gi >= 2; gi--) {
    final g = c[gi];
    final others = c.sublist(0, gi);
    final n = others.length;
    for (var mask = 1; mask < (1 << n); mask++) {
      var bits = 0, sum = 0.0;
      for (var i = 0; i < n; i++) {
        if (mask & (1 << i) != 0) {
          bits++;
          sum += others[i];
        }
      }
      if (bits >= 2 && (sum - g).abs() < 0.005) return g;
    }
  }
  return null;
}

PieceResult ocrPiece(List<OcrLine> lines) {
  final texts = <String>[rowsText(lines), readingText(lines)];
  final sc = sumClosure(texts);
  if (sc != null) return PieceResult(texts, sc, true);
  final d = decide(texts.map(parseReceipt).toList());
  return PieceResult(texts, d.val, d.ok);
}

String? batchNo(List<String> texts) {
  final reg = RegExp(r"BATCH\s*NO\D{0,6}(\d{4,7})", caseSensitive: false);
  final all = <String>[];
  for (final t in texts) {
    for (final m in reg.allMatches(t)) {
      all.add(m.group(1)!);
    }
  }
  return mostCommon(all)?.key;
}

// ───────────── الماكينة / الوحدة / التاريخ ─────────────
String? _tidLabeledRaw(String t) {
  final m = RegExp(
    r"TERMINAL\s*(?:ID)?\D{0,15}?(\d[\d\s/]{6,9}\d)",
    caseSensitive: false,
  ).firstMatch(t);
  if (m == null) return null;
  final raw = m.group(1)!.replaceAll('/', '7').replaceAll(RegExp(r'\D'), '');
  if (raw.length < 8) return null;
  final d = raw.substring(raw.length - 8);
  return tidFix[d] ?? d;
}

String? _tidLabeled(String t) {
  final d = _tidLabeledRaw(t);
  return d != null && terminals.containsKey(d) ? d : null;
}

String? _tidLoose(String t) {
  for (final tid in terminals.keys) {
    if (t.contains(tid)) return tid;
  }
  for (final m in RegExp(r"\b(503\d{5})\b").allMatches(t)) {
    var c = m.group(1)!;
    c = tidFix[c] ?? c;
    if (terminals.containsKey(c)) return c;
  }
  return null;
}

String? findTerminalIn(List<String> texts) {
  for (final t in texts) {
    final r = _tidLabeled(t);
    if (r != null) return r;
  }
  for (final t in texts) {
    final r = _tidLoose(t);
    if (r != null) return r;
  }
  return null;
}

String? findTerminalFuzzyIn(List<String> texts, int? targetRow) {
  final pool = terminals.entries
      .where((e) => targetRow == null || e.value.excelRow == targetRow)
      .map((e) => e.key)
      .toList();
  final dist = <String, int>{};
  for (final t in texts) {
    for (final run in RegExp(r"\d[\d /]{6,14}\d").allMatches(t)) {
      final digits = run
          .group(0)!
          .replaceAll('/', '7')
          .replaceAll(RegExp(r'\D'), '');
      for (var i = 0; i + 8 <= digits.length; i++) {
        final cand = digits.substring(i, i + 8);
        if (!cand.startsWith('50') && !cand.startsWith('60')) continue;
        for (final tid in pool) {
          var d = 0;
          for (var k = 0; k < 8; k++) {
            if (cand[k] != tid[k]) d++;
          }
          if (d < (dist[tid] ?? 99)) dist[tid] = d;
        }
      }
    }
  }
  if (dist.isNotEmpty) {
    final best = dist.values.reduce(math.min);
    final winners = dist.entries
        .where((e) => e.value == best)
        .map((e) => e.key)
        .toList();
    if (best <= 1 && winners.length == 1) return winners.first;
  }
  // محاولة تانية مرنة بمسافة التعديل (تتعامل مع رقم ناقص أو زيادة أو حرف شوشرة بسبب الحبر/الطيّة)
  final dist2 = <String, int>{};
  final re2 = RegExp(r'[56S][0O][\d\s/Il|!TJ\-_.:]{4,12}\d');
  for (final t in texts) {
    for (final m in re2.allMatches(t)) {
      final raw = m.group(0)!;
      final digits = raw
          .replaceAll(RegExp(r'[Oo]'), '0')
          .replaceAll('S', '5')
          .replaceAll('/', '7')
          .replaceAll(RegExp(r'\D'), '');
      if (digits.length < 7 || digits.length > 9) continue;
      for (final tid in pool) {
        final d = _editDist(digits, tid);
        if (d < (dist2[tid] ?? 99)) dist2[tid] = d;
      }
    }
  }
  if (dist2.isEmpty) return null;
  final best2 = dist2.values.reduce(math.min);
  final winners2 = dist2.entries
      .where((e) => e.value == best2)
      .map((e) => e.key)
      .toList();
  if (best2 <= 1 && winners2.length == 1) return winners2.first;
  return null;
}

int? findUnitExtraIn(List<String> texts) {
  for (final t in texts) {
    final m = RegExp(
      r"MERCHANT\s*(?:ID|10)\D{0,15}?(\d[\d\s/]{8,13}\d)",
      caseSensitive: false,
    ).firstMatch(t);
    final cands = <String>[
      if (m != null)
        m.group(1)!.replaceAll('/', '7').replaceAll(RegExp(r'\D'), ''),
      t.replaceAll(RegExp(r'\D'), ''),
    ];
    for (final d in cands) {
      final mm = RegExp(r"11470?(2[2-9]|3[01])084").firstMatch(d);
      if (mm != null && merchantCodeMap.containsKey(mm.group(1))) {
        return merchantCodeMap[mm.group(1)];
      }
    }
  }
  for (final t in texts) {
    final up = t.toUpperCase();
    for (final hint in nameHints) {
      if (hint.key.any((w) => up.contains(w))) return hint.value;
    }
  }
  return null;
}

String? findDateIn(List<String> texts) {
  // الـ OCR بيغلط: 0→O ، 1→I/l ، 8→B ، 2→Z
  final reg = RegExp(
    r"DATE\s*:?\s*([0-9OoIl]{4})\s*[-/.]\s*([0-9OoIl]{1,2})\s*[-/.]\s*([0-9OoIlBSZ]{1,2})",
    caseSensitive: false,
  );
  int? num(String s) => int.tryParse(
    s
        .replaceAll(RegExp(r'[Oo]'), '0')
        .replaceAll(RegExp(r'[Il]'), '1')
        .replaceAll('B', '8')
        .replaceAll('S', '5')
        .replaceAll('Z', '2'),
  );
  for (final t in texts) {
    final m = reg.firstMatch(t);
    if (m != null) {
      final mo = num(m.group(2)!) ?? 0;
      final d = num(m.group(3)!) ?? 0;
      if (mo < 1 || mo > 12 || d < 1 || d > 31) continue;
      return "$d.$mo";
    }
  }
  return null;
}

// عدد معاملات الباتش من إيصال الإقفال: "GRAND TOTALS / Sale (010)" (ولو اتقرا مجموع الكروت بيتطابق معاه)
int? _txnNum(String s) {
  final t = s
      .trim()
      .replaceAll(RegExp(r'[Oo]'), '0')
      .replaceAll(RegExp(r'[Il|]'), '1');
  return int.tryParse(t);
}

int? batchTxnOf(List<String> texts) {
  final grandRe = RegExp(r'GRAND|TOTALS', caseSensitive: false);
  final paren = RegExp(r'\(\s*([0-9OoIl|]{1,5})\s*\)');
  final grands = <int>[];
  final sums = <int>[];
  for (final raw in texts) {
    final gm = grandRe.firstMatch(raw);
    if (gm != null) {
      final m = paren.firstMatch(raw.substring(gm.start));
      final v = m == null ? null : _txnNum(m.group(1)!);
      if (v != null && v > 0 && v < 100000) grands.add(v);
    }
    final pre = gm != null ? raw.substring(0, gm.start) : raw;
    var sum = 0, n = 0;
    for (final m in RegExp(
      r'TOTAL(?!\s*NET)[^()\n]{0,12}\(\s*([0-9OoIl|]{1,5})\s*\)',
      caseSensitive: false,
    ).allMatches(pre)) {
      final v = _txnNum(m.group(1)!);
      if (v != null) {
        sum += v;
        n++;
      }
    }
    if (n > 0 && sum > 0) sums.add(sum);
  }
  final g = mostCommon(grands)?.key;
  final s = mostCommon(sums)?.key;
  if (g != null && s != null && g != s) {
    if (g > 0 && g < 1000)
      return g; // نثق في الإجمالي العام أكثر من مجموع الكروت
  }
  return g ?? s;
}

class Analysis {
  String? tid;
  String how;
  int? row;
  String? unitName;
  double val;
  bool ok;
  List<double> batches;
  String? date;
  String debug = '';
  int? txn; // عدد معاملات الباتش (من إيصال الإقفال)
  List<double> cands = <double>[]; // مبالغ مقترحة من نفس الإيصال (الأرجح الأول)
  String? multiNote; // v97: "اتجمع باتشين: 394 + 395" أو تنبيه ماكينتين مختلفتين
  String? nearNote; // v102: رقم الماكينة قريب من ماكينة معروفة (فرق رقم واحد)
  Analysis(
    this.tid,
    this.how,
    this.row,
    this.unitName,
    this.val,
    this.ok,
    this.batches,
    this.date,
  );
}

// تحليل صورة كاملة (ممكن فيها أكتر من إيصال)
Analysis analyzeLines(List<OcrLine> all) {
  var pieces = splitColumns(all);
  var bridged = false;
  if (pieces.length == 1 && _twoBatchMarks(readingText(all))) {
    final sb = splitBridged(all);
    if (sb != null && sb.length > 1) {
      pieces = sb;
      bridged = true;
    }
  }
  // v101: عمود فيه إيصالين لازقين في بعض (الفاصل بينهم ضيق: إيصال مايل أو طويل جنب إيصال تاني)
  // كان بيتقرا كإيصال واحد ويضيع واحد منهم (حالة القباري: 404 الطويل اتلزق في 405 واتقرا 351.58 بدل 16273.22).
  // أي عمود فيه علامتين باتش (BATCH CLOSED / BATCH NO / GRAND مرتين) بيتقسم بنفس طريقة v97 (splitBridged).
  // عمود فيه إيصال واحد عمره ما بيدخل هنا، فنتيجته زي الأول بالظبط.
  if (!bridged && pieces.length > 1) {
    final ex = <List<OcrLine>>[];
    var changed = false;
    for (final pc in pieces) {
      if (_twoBatchMarks(readingText(pc))) {
        final sb = splitBridged(pc);
        if (sb != null && sb.length > 1) {
          ex.addAll(sb);
          changed = true;
          continue;
        }
      }
      ex.add(pc);
    }
    if (changed && ex.length <= 4) {
      pieces = ex;
      bridged = true;
    }
  }
  final multi = pieces.length > 1;
  final allTexts = <String>[];
  final batches = <double>[];
  final txns = <int?>[];
  final bnos = <String?>[];
  final ptids = <String?>[];
  var allOk = true;
  final seen = <String>{};
  final seenB = <String, double>{};

  final dbg = StringBuffer('pieces=${pieces.length}\n');
  for (final pc in pieces) {
    final r = ocrPiece(pc);
    final pr = parseReceipt(r.texts[0]);
    dbg.writeln(
      '--- receipt ---\n${r.texts[0]}>> cards=${pr.bvals} sum=${pr.bsum} '
      'grand=${pr.grand} => ${r.val} ok=${r.ok}',
    );
    allTexts.addAll(r.texts);
    if (r.val <= 0) {
      allOk = false;
      continue;
    }
    final b = batchNo(r.texts);
    final key = '$b|${r.val}';
    if (b != null && seen.contains(key)) continue; // نفس الباتش اتصور مرتين
    final pt = multi ? findTerminalIn(r.texts) : null;
    if (multi && b != null) {
      // v97: نفس رقم الباتش لنفس الماكينة بمبلغ مختلف = نفس الإيصال اتقرا مرتين، منجمعهوش
      final bk = '$pt|$b';
      final prev = seenB[bk];
      if (prev != null) {
        if ((prev - r.val).abs() >= 0.005) allOk = false;
        continue;
      }
      seenB[bk] = r.val;
    }
    seen.add(key);
    batches.add(r.val);
    txns.add(batchTxnOf(r.texts));
    bnos.add(b);
    ptids.add(pt);
    allOk = allOk && r.ok;
  }
  if (bridged) {
    // سطور الشريط اللي اتشالت من الإيصالات: بتفضل للتاريخ/الوحدة بس
    final used = <OcrLine>{for (final pc in pieces) ...pc};
    final rest = [for (final l in all) if (!used.contains(l)) l];
    if (rest.isNotEmpty) allTexts.add(readingText(rest));
  }
  var total = round2(batches.fold(0.0, (a, b) => a + b));
  var ok = allOk && batches.isNotEmpty;
  final distinctB = {for (final b in bnos) if (b != null) b}.length >= 2;

  // شبكة أمان: لو التقسيم مش مؤكد جرّب الصورة كلها
  // (v97: إلا لو الصورة فيها باتشات مختلفة فعلاً: الصورة كلها بتقرا باتش واحد بس وبتضيّع التاني)
  if (multi && !ok && !bridged && !distinctB) {
    final r = ocrPiece(all);
    allTexts.addAll(r.texts);
    if (r.val > 0 && (r.ok || batches.isEmpty)) {
      total = r.val;
      ok = r.ok;
      batches
        ..clear()
        ..add(r.val);
      txns
        ..clear()
        ..add(batchTxnOf(r.texts));
      bnos
        ..clear()
        ..add(batchNo(r.texts));
      ptids.clear();
    }
  }

  final date = findDateIn(allTexts);
  var tid = findTerminalIn(allTexts);
  var how = 'terminal';
  String? nearNote; // v102: رقم قريب من ماكينة معروفة
  int? row;
  String? name;
  if (tid == null) {
    final u0 = findUnitExtraIn(allTexts);
    tid = findTerminalFuzzyIn(allTexts, u0);
    how = 'fuzzy';
    if (tid == null) {
      tid = discoverTerminal(allTexts); // ماكينة جديدة لوحدة معروفة
      if (tid != null) how = 'new-terminal';
      nearNote = lastNearTidNote;
    }
  }
  if (tid != null) {
    tid = tidAlias[tid] ?? tid;
    final info = terminals[tid]!;
    row = info.excelRow;
    name = info.unitName;
  } else {
    how = 'none';
    final u = findUnitExtraIn(allTexts);
    if (u != null) {
      row = u;
      name = rowNames[u];
      how = 'name/merchant';
    }
  }
  String? multiNote;
  final tidSet = {for (final t in ptids) if (t != null) t};
  if (tidSet.length >= 2) {
    // v97: باتشين لماكينتين مختلفتين في صورة واحدة: منجمعش، بناخد اللي للماكينة الأساسية بس ونراجع
    final keep = <int>[
      for (var i = 0; i < batches.length; i++)
        if (ptids[i] == null || ptids[i] == tid) i,
    ];
    if (keep.isNotEmpty && keep.length < batches.length) {
      final kb = [for (final i in keep) batches[i]];
      final kt = [for (final i in keep) txns[i]];
      batches
        ..clear()
        ..addAll(kb);
      txns
        ..clear()
        ..addAll(kt);
      total = round2(batches.fold(0.0, (a, b) => a + b));
    }
    ok = false;
    multiNote =
        'الصورة فيها باتشين لماكينتين مختلفتين (${tidSet.join(' و ')}) — راجع';
  } else if (batches.length >= 2 && bnos.length == batches.length) {
    final n = batches.length;
    multiNote =
        'اتجمع ${n == 2 ? 'باتشين' : '$n باتشات'}: ${bnos.map(_bnoShort).join(' + ')}';
  }
  final result = Analysis(tid, how, row, name, total, ok, batches, date);
  result.multiNote = multiNote;
  result.nearNote = nearNote;
  result.debug = (bridged ? 'split=bridged\n' : '') + dbg.toString();
  result.cands = candidateAmounts(allTexts);
  result.txn = (txns.isNotEmpty && txns.every((e) => e != null))
      ? txns.fold<int>(0, (a, e) => a + e!)
      : null;
  return result;
}

double round2(double val) => double.parse(val.toStringAsFixed(2));

// دمج القراءة التانية (الصورة المحسّنة) في القراءة الأولى.
// بترجع قيمة المبلغ التانية لو متعارضة مع الأولى (علشان تتراجع)، وإلا null.
// BATCH CLOSED: الشكل الأصلي + أخطاء OCR الشائعة (CL0SED / BATCHCLOSED / BATCH CL OSED / B4TCH ...)
final RegExp _kBatchClosedStrict = RegExp(r'BATCH\s*CLOS', caseSensitive: false);
final RegExp _kBatchClosedLoose = RegExp(
  r'B\s?[A4]\s?T\s?C\s?H\s*C\s?[L1I|]\s?[O0Q]\s?[S5]',
  caseSensitive: false,
);
bool _hasBatchClosedStrict(String t) =>
    _kBatchClosedStrict.hasMatch(t.toUpperCase());
bool _hasBatchClosedText(String t) {
  final u = t.toUpperCase();
  return _kBatchClosedStrict.hasMatch(u) || _kBatchClosedLoose.hasMatch(u);
}

// القراءة التانية لازمة؟ نفس الشروط القديمة بالظبط، والفرق الوحيد: لو BATCH CLOSED اتقرت بحروف غلط بسيطة
// بنعتبرها موجودة - بس بشرط إن التاريخ ورقم العمليات اتقروا (علشان القراءة التانية كانت بتكمّلهم)
bool _needSecondRead(Analysis a, String text, bool hasReprint) {
  if (!a.ok || a.tid == null || a.row == null || a.val <= 0 || hasReprint) {
    return true;
  }
  if (_hasBatchClosedStrict(text)) return false;
  if (!_hasBatchClosedText(text)) return true;
  return a.date == null || a.txn == null;
}

double? mergeSecondRead(Analysis a, Analysis b) {
  a.cands = mergeCands(a.cands, b.cands);
  if (a.tid == null && b.tid != null) {
    a.tid = b.tid;
    a.row = b.row;
    a.unitName = b.unitName;
    a.how = b.how;
  } else if (a.row == null && b.row != null) {
    a.row = b.row;
    a.unitName = b.unitName;
    a.how = b.how;
  }
  a.date ??= b.date;
  a.txn ??= b.txn;
  if (b.val <= 0) return null;
  // قراءة مقطوعة (مثل 49.95 بدل 49995.99): فرق أكبر من 5 أضعاف = مش قراءة حقيقية
  if (a.val > 0 && (b.val < a.val / 5 || b.val > a.val * 5)) return null;
  if (a.val <= 0) {
    a.val = b.val;
    a.ok = b.ok;
    a.multiNote = b.multiNote;
    a.batches = [...b.batches];
    a.txn = b.txn ?? a.txn;
    return null;
  }
  if ((a.val - b.val).abs() < 0.005) return null; // القراءتين متطابقتين
  if (!a.ok && b.ok) {
    // الأولى مش مؤكدة والتانية مؤكدة بمجموع الكروت -> نعتمد التانية
    a.val = b.val;
    a.ok = true;
    a.multiNote = b.multiNote;
    a.batches = [...b.batches];
    a.txn = b.txn ?? a.txn;
    return null;
  }
  if (a.ok && !b.ok) return null; // الأولى مؤكدة، نتجاهل التانية
  a.ok = false; // قراءتين مختلفتين: لازم مراجعة
  return b.val;
}

// بيحوّل صفحات ملف PDF لصور PNG (بيستخدم في حالة مفيش صور)
Future<List<File>> extractPdfPages(File pdf) async {
  final out = <File>[];
  try {
    final bytes = await pdf.readAsBytes();
    final dir = Directory('$tmpDir/pdf')..createSync(recursive: true);
    var i = 0;
    await for (final page in Printing.raster(bytes, dpi: 220)) {
      i++;
      final png = await page.toPng();
      final f = File('${dir.path}/pdf${bytes.length}_p$i.png');
      await f.writeAsBytes(png);
      out.add(f);
    }
  } catch (_) {}
  return out;
}

// ───────────────────── مسارات المجلدات ─────────────────────
const String root = '/storage/emulated/0';
final String baseDir = '$root/A2R@POS'; // v102: كان '$root/all'
final String oldBaseDir = '$root/all'; // الفولدر القديم: بيتنسخ منه مرة واحدة وبيفضل زي ما هو
final String rawImagesDir = '$baseDir/raw_images';
String outputDir = '$baseDir/output'; // ممكن المستخدم يغيّره من الشاشة
final String defaultOutputDir = '$baseDir/output';
final String tmpDir = '$baseDir/.tmp';
// مجلد مؤقت خاص بإيصالات الدفع: تاب التقفيل بيمسح tmpDir في آخر فحصه وكان بيمسح ملفات العد وهي شغالة
final String mTmpDir = '$baseDir/.tmp_m';
void _ensureMTmp() {
  try {
    Directory(mTmpDir).createSync(recursive: true);
  } catch (_) {}
}

final String cfgPath = '$baseDir/.app_cfg.json';

String baseName(String path) => path.split('/').last;

List<Directory> _subDirs(String path) {
  try {
    final dir = Directory(path);
    if (!dir.existsSync()) return [];
    return dir.listSync().whereType<Directory>().toList();
  } catch (_) {
    return [];
  }
}

List<Directory> findWhatsAppImageDirs() {
  final out = <Directory>[];

  void checkAndAdd(String p) {
    final d = Directory(p);
    if (d.existsSync() && !out.any((x) => x.path == d.path)) {
      out.add(d);
    }
  }

  checkAndAdd(
    '$root/Android/media/com.whatsapp/WhatsApp/accounts/1003/Media/WhatsApp Images',
  );
  checkAndAdd(
    '$root/Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Images',
  );
  checkAndAdd('$root/WhatsApp/Media/WhatsApp Images');

  final mediaDir = Directory('$root/Android/media');
  if (mediaDir.existsSync()) {
    for (final pkg in _subDirs(mediaDir.path)) {
      if (baseName(pkg.path).toLowerCase().contains('whatsapp')) {
        checkAndAdd('${pkg.path}/Media/WhatsApp Images');
        checkAndAdd('${pkg.path}/WhatsApp/Media/WhatsApp Images');
        for (final acc in _subDirs('${pkg.path}/WhatsApp/accounts')) {
          checkAndAdd('${acc.path}/Media/WhatsApp Images');
        }
        for (final acc in _subDirs('${pkg.path}/accounts')) {
          checkAndAdd('${acc.path}/Media/WhatsApp Images');
        }
      }
    }
  }

  for (final d in _subDirs(root)) {
    if (baseName(d.path).toLowerCase().startsWith('whatsapp')) {
      checkAndAdd('${d.path}/Media/WhatsApp Images');
    }
  }

  return out;
}

DateTime fileDate(File f) {
  final m = RegExp(r'-(\d{8})-').firstMatch(baseName(f.path));
  if (m != null) {
    final s = m.group(1)!;
    final d = DateTime.tryParse(
      '${s.substring(0, 4)}-${s.substring(4, 6)}-${s.substring(6, 8)}',
    );
    if (d != null) return d;
  }
  return f.lastModifiedSync();
}

Map<String, dynamic> _readCfg() {
  try {
    final v = readJsonSafe(cfgPath);
    if (v is Map) return Map<String, dynamic>.from(v);
  } catch (_) {}
  return <String, dynamic>{};
}

void _writeCfg(Map<String, dynamic> m) {
  writeJsonSafe(cfgPath, m);
}

String? loadFolder() => _readCfg()['folder'] as String?;

void saveFolder(String? f) {
  final m = _readCfg();
  m['folder'] = f;
  _writeCfg(m);
}

String? loadOutDir() => _readCfg()['out'] as String?;

void saveOutDir(String? f) {
  final m = _readCfg();
  m['out'] = f;
  _writeCfg(m);
}

// ───────────────── معالجة الصور (تدوير / تحسين) - بتشتغل في Isolate ─────────────────
// بتصلّح اتجاه الـ EXIF وبتدوّر الصورة لو deg != 0. بترجع true لو كتبت ملف جديد.
bool _fixImage(String src, String dst, int deg) {
  final bytes = File(src).readAsBytesSync();
  // تسريع: لو مفيش تدوير مطلوب والـ EXIF طبيعي، بننسخ الملف من غير ما نفك الصورة كلها (أسرع بكتير)
  if (deg == 0) {
    try {
      final ex = img.decodeJpgExif(bytes);
      final o = ex?.imageIfd.orientation ?? 1;
      if (o == 1) {
        if (src != dst) File(src).copySync(dst);
        return false;
      }
    } catch (_) {}
  }
  var im = img.decodeImage(bytes);
  if (im == null) {
    if (src != dst) File(src).copySync(dst);
    return false;
  }
  var ori = 1;
  try {
    ori = im.exif.imageIfd.orientation ?? 1;
  } catch (_) {}
  if (deg == 0 && ori == 1) {
    if (src != dst) File(src).copySync(dst);
    return false;
  }
  im = img.bakeOrientation(im);
  if (deg != 0) im = img.copyRotate(im, angle: deg);
  File(dst).writeAsBytesSync(img.encodeJpg(im, quality: 92));
  return true;
}

// v109: صورة شاشة فيها تموجات (moiré): تصغير بالمتوسط + تنعيم يشيل الخطوط الرفيعة، وبعدين تكبير للقراءة
void _demoireImage(String src, String dst) {
  var im = img.decodeImage(File(src).readAsBytesSync());
  if (im == null) throw Exception('decode failed');
  im = img.bakeOrientation(im);
  im = img.grayscale(im);
  final wSmall = math.min(im.width, 900);
  im = img.copyResize(
    im,
    width: wSmall,
    interpolation: img.Interpolation.average,
  );
  im = img.gaussianBlur(im, radius: 1);
  im = img.copyResize(
    im,
    width: (wSmall * 1.8).round(),
    interpolation: img.Interpolation.cubic,
  );
  im = img.adjustColor(im, contrast: 1.5);
  File(dst).writeAsBytesSync(img.encodeJpg(im, quality: 95));
}

Future<void> demoireImageAsync(String src, String dst) =>
    Isolate.run(() => _demoireImage(src, dst));

// نسخة محسّنة للقراءة التانية: رمادي + كونتراست + تكبير/تصغير لمقاس مناسب للـ OCR
void _enhanceImage(String src, String dst) {
  var im = img.decodeImage(File(src).readAsBytesSync());
  if (im == null) throw Exception('decode failed');
  im = img.bakeOrientation(im);
  im = img.grayscale(im);
  im = img.adjustColor(im, contrast: 1.6);
  if (im.width < 1800) {
    im = img.copyResize(
      im,
      width: (im.width * 1.6).round(),
      interpolation: img.Interpolation.cubic,
    );
  } else if (im.width > 2600) {
    im = img.copyResize(
      im,
      width: 2200,
      interpolation: img.Interpolation.linear,
    );
  }
  File(dst).writeAsBytesSync(img.encodeJpg(im, quality: 95));
}

// ───────── إزالة الخط الأحمر: الحبر الأحمر ساطع في القناة الحمرا (بيبان أبيض) والكتابة السودا غامقة فيها،
// فبنستخدم القناة الحمرا لوحدها كصورة رمادي. كده الخط بيختفي والكتابة تفضل ─────────
void _redRemove(String src, String dst) {
  final im = img.decodeImage(File(src).readAsBytesSync());
  if (im == null) throw Exception('decode');
  final out = img.Image(width: im.width, height: im.height);
  for (var y = 0; y < im.height; y++) {
    for (var x = 0; x < im.width; x++) {
      final px = im.getPixel(x, y);
      // نفس معادلة النسخة الأصلية (Kotlin ColorMatrix) اللي شغالة في العادي: القناة الحمرا لوحدها
      final v = px.r.toInt();
      out.setPixelRgb(x, y, v, v, v);
    }
  }
  File(dst).writeAsBytesSync(img.encodeJpg(out, quality: 92));
}

// ───────── عدّ المستطيلات البيضا (الإيصالات) من شكل الصورة من غير OCR ─────────
// بيرجّع null لو الخلفية بيضا (الإيصالات مش بتتميز) أو الصورة مش مناسبة، فمش بيصوّت وقتها
int? _rectCountPage(String src) {
  try {
    var im = img.decodeImage(File(src).readAsBytesSync());
    if (im == null) return null;
    im = img.copyResize(
      im,
      width: 700,
      interpolation: img.Interpolation.average,
    );
    final W = im.width, H = im.height;
    final mask = List<Uint8List>.generate(H, (_) => Uint8List(W));
    var on = 0;
    for (var y = 0; y < H; y++) {
      for (var x = 0; x < W; x++) {
        final px = im.getPixel(x, y);
        final r = px.r.toInt(), g = px.g.toInt(), b = px.b.toInt();
        final mx = math.max(r, math.max(g, b)),
            mn = math.min(r, math.min(g, b));
        if ((r + g + b) / 3 > 165 && mx - mn < 45) {
          mask[y][x] = 1;
          on++;
        }
      }
    }
    final cov = on / (W * H);
    if (cov > 0.82 || cov < 0.15) return null;
    // الأعمدة
    final colF = List<double>.filled(W, 0);
    for (var x = 0; x < W; x++) {
      var c = 0;
      for (var y = 0; y < H; y++) {
        c += mask[y][x];
      }
      colF[x] = c / H;
    }
    final bands = <List<int>>[];
    var st = -1;
    for (var x = 0; x <= W; x++) {
      final hi = x < W && colF[x] > 0.35;
      if (hi && st < 0) st = x;
      if (!hi && st >= 0) {
        if (bands.isNotEmpty && st - bands.last[1] < W * 0.015) {
          bands.last[1] = x;
        } else {
          bands.add([st, x]);
        }
        st = -1;
      }
    }
    final cols = bands.where((b) => b[1] - b[0] > W * 0.08).toList();
    if (cols.isEmpty || cols.length > 8) return null;
    var total = 0;
    for (final c in cols) {
      final w0 = c[1] - c[0];
      var runStart = -1, gap = 0;
      for (var y = 0; y <= H; y++) {
        var f = 0.0;
        if (y < H) {
          var s2 = 0;
          for (var x = c[0]; x < c[1]; x++) {
            s2 += mask[y][x];
          }
          f = s2 / w0;
        }
        final hi = y < H && f > 0.5;
        if (hi) {
          if (runStart < 0) runStart = y;
          gap = 0;
        } else if (runStart >= 0) {
          gap++;
          if (gap >= 4 || y >= H) {
            final end = y - gap;
            if (end - runStart > H * 0.12) total++;
            runStart = -1;
            gap = 0;
          }
        }
      }
    }
    return total;
  } catch (_) {
    return null;
  }
}

Future<bool> fixImageAsync(String src, String dst, int deg) =>
    Isolate.run(() => _fixImage(src, dst, deg));

Future<void> redRemoveAsync(String src, String dst) async {
  try {
    final ok = await _chan.invokeMethod<bool>('nativeRedRemove', {
      'src': src,
      'dst': dst,
    });
    if (ok == true) return;
  } catch (_) {}
  await Isolate.run(() => _redRemove(src, dst));
}

// التصغير لعرض 700 بيتعمل في Kotlin (نفس حساب Dart بالظبط، والناتج PNG من غير فقد) فـ Dart بيقرا صورة صغيرة بس.
// لو الأصلية فشلت (أو الصورة متلفّة EXIF) بنرجع لطريقة Dart القديمة كاملة.
Future<int?> rectCountAsync(String src) async {
  final prep = '$src.r700.png';
  try {
    final ok = await _chan.invokeMethod<bool>('nativeRectPrep', {
      'src': src,
      'dst': prep,
    });
    if (ok == true && File(prep).existsSync()) {
      final v = await Isolate.run(() => _rectCountPage(prep));
      try {
        File(prep).deleteSync();
      } catch (_) {}
      return v;
    }
  } catch (_) {}
  try {
    File(prep).deleteSync();
  } catch (_) {}
  return Isolate.run(() => _rectCountPage(src));
}

// النسخة الأصلية (Kotlin) بقت بتلفّ صور الكاميرا حسب الـ EXIF بنفسها، فبتشتغل على كل الصور.
// Dart (أبطأ) بقى احتياطي بس لو الأصلية فشلت.
Future<void> enhanceImageAsync(String src, String dst) async {
  try {
    final ok = await _chan.invokeMethod<bool>('nativeEnhance', {
      'src': src,
      'dst': dst,
    });
    if (ok == true) return;
  } catch (_) {}
  await Isolate.run(() => _enhanceImage(src, dst));
}

// ───────────────── سكانر الباتش: قص الإيصال من الصورة + تعديل المنظور + تحسين (زي كام سكانر) ─────────────────
// الفكرة: الورقة البيضا (الباتش) أفتح من الخلفية (ترابيزة/إيد/أرضية). بنفصل الورقة بحدّ Otsu،
// بنطلّع أكبر مكوّن، بنفرد منظوره (4 أركان)، وبعدين بنشيل الظلال ونبيّض الورقة ونغمّق الكتابة.
int _otsu(List<int> hist, int total) {
  var sumAll = 0;
  for (var i = 0; i < 256; i++) {
    sumAll += i * hist[i];
  }
  var wb = 0, sb = 0, th = 128;
  var best = -1.0;
  for (var t = 0; t < 256; t++) {
    wb += hist[t];
    if (wb == 0) continue;
    final wf = total - wb;
    if (wf == 0) break;
    sb += t * hist[t];
    final mb = sb / wb;
    final mf = (sumAll - sb) / wf;
    final v = wb.toDouble() * wf * (mb - mf) * (mb - mf);
    if (v > best) {
      best = v;
      th = t;
    }
  }
  return th;
}

List<double> _trimRange(List<double> v, double f) {
  final s = List<double>.from(v)..sort();
  final k = (s.length * f).floor();
  return [s[k], s[s.length - 1 - k]];
}

int _ci(int v, int lo, int hi) => v < lo ? lo : (v > hi ? hi : v);
double _cd(double v, double lo, double hi) => v < lo ? lo : (v > hi ? hi : v);

// خط مستقيم q = m*p + k بأقل مربعات مع استبعاد النقط الشاردة. null لو النقط قليلة.
List<double>? _fitLine(List<double?> qs, List<double> ps, int skip) {
  var pp = <double>[];
  var qq = <double>[];
  for (var b = skip; b < qs.length - skip; b++) {
    final q = qs[b];
    if (q != null) {
      pp.add(ps[b]);
      qq.add(q);
    }
  }
  if (pp.length < 4) return null;
  var m = 0.0, k = 0.0;
  for (var iter = 0; iter < 2; iter++) {
    final n = pp.length;
    var sp = 0.0, sq = 0.0, spp = 0.0, spq = 0.0;
    for (var i = 0; i < n; i++) {
      sp += pp[i];
      sq += qq[i];
      spp += pp[i] * pp[i];
      spq += pp[i] * qq[i];
    }
    final d = n * spp - sp * sp;
    if (d.abs() < 1e-9) {
      m = 0.0;
      k = sq / n;
      break;
    }
    m = (n * spq - sp * sq) / d;
    k = (sq - m * sp) / n;
    final res = <double>[
      for (var i = 0; i < n; i++) (qq[i] - (m * pp[i] + k)).abs(),
    ]..sort();
    final lim = math.max(1.5, 2.5 * res[res.length ~/ 2]);
    final np = <double>[];
    final nq = <double>[];
    for (var i = 0; i < n; i++) {
      if ((qq[i] - (m * pp[i] + k)).abs() <= lim) {
        np.add(pp[i]);
        nq.add(qq[i]);
      }
    }
    if (np.length < 4) break;
    pp = np;
    qq = nq;
  }
  return [m, k];
}

// أركان الورقة [tlx,tly,trx,try,blx,bly,brx,bry] بإحداثيات الصورة الصغيرة
List<double>? _quadOfComponent(
  List<int> pts,
  Int32List lab,
  int cid,
  int sw,
  int sh,
) {
  final bx = <double>[];
  final by = <double>[];
  for (final idx in pts) {
    final x = idx % sw, y = idx ~/ sw;
    var edge = false;
    if (x == 0 || x == sw - 1 || y == 0 || y == sh - 1) {
      edge = true;
    } else if (lab[idx - 1] != cid ||
        lab[idx + 1] != cid ||
        lab[idx - sw] != cid ||
        lab[idx + sw] != cid) {
      edge = true;
    }
    if (edge) {
      bx.add(x.toDouble());
      by.add(y.toDouble());
    }
  }
  if (bx.length < 20) return null;

  // أصغر مستطيل مايل يحيط بالورقة
  var bestArea = double.infinity;
  var bestDeg = 0;
  for (var deg = 0; deg < 90; deg += 2) {
    final t = deg * math.pi / 180;
    final c = math.cos(t), s = math.sin(t);
    final us = <double>[];
    final vs = <double>[];
    for (var i = 0; i < bx.length; i++) {
      us.add(bx[i] * c + by[i] * s);
      vs.add(-bx[i] * s + by[i] * c);
    }
    final ur = _trimRange(us, 0.006);
    final vr = _trimRange(vs, 0.006);
    final area = (ur[1] - ur[0]) * (vr[1] - vr[0]);
    if (area < bestArea) {
      bestArea = area;
      bestDeg = deg;
    }
  }
  final t0 = bestDeg * math.pi / 180;
  final eu = <double>[math.cos(t0), math.sin(t0)];
  final ev = <double>[-math.sin(t0), math.cos(t0)];
  final cands = <List<double>>[
    eu,
    <double>[-eu[0], -eu[1]],
    ev,
    <double>[-ev[0], -ev[1]],
  ];
  var ex = cands[0], ey = cands[0];
  for (final c in cands) {
    if (c[0] > ex[0]) ex = c;
    if (c[1] > ey[1]) ey = c;
  }
  final ax = <double>[];
  final ay = <double>[];
  for (var i = 0; i < bx.length; i++) {
    ax.add(bx[i] * ex[0] + by[i] * ex[1]);
    ay.add(bx[i] * ey[0] + by[i] * ey[1]);
  }
  final xr = _trimRange(ax, 0.006);
  final yr = _trimRange(ay, 0.006);
  final vertical = (yr[1] - yr[0]) >= (xr[1] - xr[0]);
  final lp = vertical ? ay : ax; // على طول الورقة
  final lq = vertical ? ax : ay; // عرض الورقة
  final l0 = vertical ? yr[0] : xr[0];
  final l1 = vertical ? yr[1] : xr[1];
  if (l1 - l0 < 4) return null;
  const nbins = 24;
  final lo = List<double?>.filled(nbins, null);
  final loP = List<double>.filled(nbins, 0.0);
  final hi = List<double?>.filled(nbins, null);
  final hiP = List<double>.filled(nbins, 0.0);
  for (var i = 0; i < lp.length; i++) {
    final p = lp[i], q = lq[i];
    if (p < l0 || p > l1) continue;
    final b = math.min(nbins - 1, ((p - l0) / (l1 - l0) * nbins).floor());
    final cl = lo[b];
    if (cl == null || q < cl) {
      lo[b] = q;
      loP[b] = p;
    }
    final ch = hi[b];
    if (ch == null || q > ch) {
      hi[b] = q;
      hiP[b] = p;
    }
  }
  final lowFit =
      _fitLine(lo, loP, 2) ?? <double>[0.0, vertical ? xr[0] : yr[0]];
  final highFit =
      _fitLine(hi, hiP, 2) ?? <double>[0.0, vertical ? xr[1] : yr[1]];
  double qLow(double p) => lowFit[0] * p + lowFit[1];
  double qHigh(double p) => highFit[0] * p + highFit[1];
  List<double> toImg(double a, double b) => <double>[
    a * ex[0] + b * ey[0],
    a * ex[1] + b * ey[1],
  ];
  final List<double> tl, tr, bl, br;
  if (vertical) {
    tl = toImg(qLow(l0), l0);
    tr = toImg(qHigh(l0), l0);
    bl = toImg(qLow(l1), l1);
    br = toImg(qHigh(l1), l1);
  } else {
    tl = toImg(l0, qLow(l0));
    bl = toImg(l0, qHigh(l0));
    tr = toImg(l1, qLow(l1));
    br = toImg(l1, qHigh(l1));
  }
  return <double>[tl[0], tl[1], tr[0], tr[1], bl[0], bl[1], br[0], br[1]];
}

double _quadArea(List<double> q) {
  // tl, tr, br, bl
  final xs = [q[0], q[2], q[6], q[4]];
  final ys = [q[1], q[3], q[7], q[5]];
  var s = 0.0;
  for (var i = 0; i < 4; i++) {
    final j = (i + 1) % 4;
    s += xs[i] * ys[j] - xs[j] * ys[i];
  }
  return s.abs() / 2;
}

double _dist(double x1, double y1, double x2, double y2) =>
    math.sqrt((x1 - x2) * (x1 - x2) + (y1 - y2) * (y1 - y2));

// بيرجّع أركان كل باتش في الصورة (بإحداثيات الصورة الأصلية). فاضي = مش عارف يلاقي ورقة.
// mode 0: الكشف الأصلي (سطوع Otsu). mode 1: احتياطي بالتشبّع (الورقة رمادي/أبيض والترابيزة/الإيد ملوّنة).
// mode 2: احتياطي لو الخلفية فاتحة: Otsu تاني على البكسلات الفاتحة بس (الورقة أفتح من الترابيزة الفاتحة).
List<List<double>> _detectReceipts(
  img.Image im, {
  int mode = 0,
  bool allowFull = true,
}) {
  final w = im.width, h = im.height;
  final s = 480.0 / math.max(w, h);
  final sw = math.max(16, (w * s).round());
  final sh = math.max(16, (h * s).round());
  final small = img.copyResize(
    im,
    width: sw,
    height: sh,
    interpolation: img.Interpolation.linear,
  );
  final total = sw * sh;
  final lum = Uint8List(total);
  final hist = List<int>.filled(256, 0);
  for (var y = 0; y < sh; y++) {
    for (var x = 0; x < sw; x++) {
      final p = small.getPixel(x, y);
      final l = _ci(
        ((p.r * 299 + p.g * 587 + p.b * 114) ~/ 1000).toInt(),
        0,
        255,
      );
      lum[y * sw + x] = l;
      hist[l]++;
    }
  }
  var th = _otsu(hist, total);
  if (mode == 2 || mode == 3) {
    // الورقة أفتح من الترابيزة الفاتحة: Otsu تاني (ولو mode 3 تالت) على البكسلات الفاتحة بس
    for (var lvl = 0; lvl < (mode == 3 ? 2 : 1); lvl++) {
      final h2 = List<int>.filled(256, 0);
      var t2 = 0;
      for (var i = 0; i < total; i++) {
        if (lum[i] > th) {
          h2[lum[i]]++;
          t2++;
        }
      }
      if (t2 < total * 0.05) return [];
      final th2 = _otsu(h2, t2);
      if (th2 - th < 8) return [];
      th = th2;
    }
  } else if (mode == 1) {
    final sat = Uint8List(total);
    final sh2 = List<int>.filled(256, 0);
    for (var y = 0; y < sh; y++) {
      for (var x = 0; x < sw; x++) {
        final p = small.getPixel(x, y);
        final r = p.r.toInt(), g = p.g.toInt(), b = p.b.toInt();
        final mx = math.max(r, math.max(g, b)),
            mn = math.min(r, math.min(g, b));
        final sv = mx == 0 ? 0 : _ci(((mx - mn) * 255 / mx).round(), 0, 255);
        sat[y * sw + x] = sv;
        sh2[sv]++;
      }
    }
    final ts = _otsu(sh2, total);
    if (ts < 8) return []; // الصورة كلها رمادي تقريباً: التشبّع مش هيفرّق
    final darkCut = (th * 0.6).round();
    for (var i = 0; i < total; i++) {
      lum[i] = (sat[i] <= ts && lum[i] > darkCut) ? 255 : 0;
    }
    th = 127;
  }
  final lab = Int32List(total);
  final comps = <List<int>>[];
  final stack = <int>[];
  var cid = 0;
  for (var i0 = 0; i0 < total; i0++) {
    if (lum[i0] <= th || lab[i0] != 0) continue;
    cid++;
    final pts = <int>[];
    lab[i0] = cid;
    stack.add(i0);
    while (stack.isNotEmpty) {
      final i = stack.removeLast();
      pts.add(i);
      final x = i % sw, y = i ~/ sw;
      if (x > 0 && lum[i - 1] > th && lab[i - 1] == 0) {
        lab[i - 1] = cid;
        stack.add(i - 1);
      }
      if (x < sw - 1 && lum[i + 1] > th && lab[i + 1] == 0) {
        lab[i + 1] = cid;
        stack.add(i + 1);
      }
      if (y > 0 && lum[i - sw] > th && lab[i - sw] == 0) {
        lab[i - sw] = cid;
        stack.add(i - sw);
      }
      if (y < sh - 1 && lum[i + sw] > th && lab[i + sw] == 0) {
        lab[i + sw] = cid;
        stack.add(i + sw);
      }
    }
    comps.add(pts);
  }
  if (comps.isEmpty) return [];
  final order = List<int>.generate(comps.length, (i) => i)
    ..sort((a, b) => comps[b].length.compareTo(comps[a].length));
  final mainSize = comps[order.first].length;
  if (mainSize < total * 0.04) return [];
  if (mainSize > total * 0.9) {
    if (mode != 0 || !allowFull) return [];
    // الصورة كلها ورقة (سكرين/اسكانر جاهز): بس نحسّنها
    return [
      [
        0.0,
        0.0,
        w.toDouble(),
        0.0,
        0.0,
        h.toDouble(),
        w.toDouble(),
        h.toDouble(),
      ],
    ];
  }
  final out = <List<double>>[];
  for (final oi in order) {
    final pts = comps[oi];
    if (out.length >= 4) break;
    if (pts.length < mainSize * 0.3 || pts.length < total * 0.02) break;
    final q = _quadOfComponent(pts, lab, oi + 1, sw, sh);
    if (q == null) continue;
    final area = _quadArea(q);
    if (area <= 0 || pts.length / area < 0.45) continue;
    out.add(<double>[for (final v in q) v / s]);
  }
  // لو في أكتر من باتش في الصورة: رتّبهم شمال ليمين (أو فوق لتحت لو فوق بعض)
  out.sort((a, b) {
    final acx = (a[0] + a[2] + a[4] + a[6]) / 4,
        bcx = (b[0] + b[2] + b[4] + b[6]) / 4;
    final acy = (a[1] + a[3] + a[5] + a[7]) / 4,
        bcy = (b[1] + b[3] + b[5] + b[7]) / 4;
    final aw = _dist(a[0], a[1], a[2], a[3]),
        bw = _dist(b[0], b[1], b[2], b[3]);
    if ((acx - bcx).abs() > math.min(aw, bw) * 0.5) return acx.compareTo(bcx);
    return acy.compareTo(bcy);
  });
  return out;
}

// Crop safety v9: only geometry checks, no extra image pass or OCR.
const int kCropVersion = 9;
const List<double> kFullQuad = [0, 0, 1, 0, 0, 1, 1, 1];
bool safeCropQuad(
  List<double> q,
  double w,
  double h, {
  bool automatic = false,
}) {
  if (q.length != 8 || w <= 0 || h <= 0) return false;
  for (var i = 0; i < 8; i++) {
    if (!q[i].isFinite || q[i] < 0 || q[i] > (i.isEven ? w : h)) return false;
  }
  final ids = [0, 1, 3, 2];
  double? sign;
  for (var j = 0; j < 4; j++) {
    final a = ids[j] * 2, b = ids[(j + 1) % 4] * 2, c = ids[(j + 2) % 4] * 2;
    final cross =
        (q[b] - q[a]) * (q[c + 1] - q[b + 1]) -
        (q[b + 1] - q[a + 1]) * (q[c] - q[b]);
    if (cross.abs() < 0.000001 || (sign != null && sign * cross <= 0))
      return false;
    sign = cross;
  }
  if (_quadArea(q) < w * h * 0.001) return false;
  if (automatic) {
    final top = _dist(q[0], q[1], q[2], q[3]),
        bottom = _dist(q[4], q[5], q[6], q[7]);
    if (math.min(top, bottom) <= 0 ||
        math.max(top, bottom) / math.min(top, bottom) > 1.8)
      return false;
    // A long full-frame receipt must not turn into only its bright upper patch.
    final xs = [q[0], q[2], q[4], q[6]], ys = [q[1], q[3], q[5], q[7]];
    if (h / w > 2.5 && (ys.reduce(math.max) - ys.reduce(math.min)) < h * .92)
      return false;
    if (w / h > 2.5 && (xs.reduce(math.max) - xs.reduce(math.min)) < w * .92)
      return false;
  }
  return true;
}

// ثقة التحديد (0..1): الإيصال مستطيل طويل وضيق ومش هو الصورة كلها ولا حتة صغيرة
double _quadScore(List<double> q, int iw, int ih) {
  final wq =
      (_dist(q[0], q[1], q[2], q[3]) + _dist(q[4], q[5], q[6], q[7])) / 2;
  final hq =
      (_dist(q[0], q[1], q[4], q[5]) + _dist(q[2], q[3], q[6], q[7])) / 2;
  if (wq <= 0 || hq <= 0) return 0.0;
  final ratio = math.max(wq, hq) / math.min(wq, hq);
  final frac = _quadArea(q) / (iw * ih);
  final rs = ((ratio - 1.3) / 0.9).clamp(0.0, 1.0).toDouble();
  final ars = frac > 0.92
      ? 0.0
      : (frac < 0.03 ? 0.0 : (frac < 0.08 ? (frac - 0.03) / 0.05 : 1.0));
  return 0.55 * rs + 0.45 * ars;
}

class _Det {
  final List<List<double>> quads;
  final double conf;
  const _Det(this.quads, this.conf);
}

// بيجرّب طرق الكشف بالترتيب: أول نتيجة واثقة بيقف عندها (مفيش وقت زيادة)، ولو مفيش بيختار الأعلى ثقة
_Det _detectBest(img.Image im) {
  var best = <List<double>>[];
  var bs = -1.0;
  for (var k = 0; k < 5; k++) {
    List<List<double>> qd;
    try {
      qd = k == 0
          ? _detectReceipts(im, allowFull: false)
          : (k == 4 ? _detectReceipts(im) : _detectReceipts(im, mode: k));
    } catch (_) {
      continue;
    }
    if (qd.isEmpty) continue;
    if (qd.any(
      (q) => !safeCropQuad(
        q,
        im.width.toDouble(),
        im.height.toDouble(),
        automatic: true,
      ),
    )) {
      return const _Det([], 0); // fail closed immediately, no slower retries
    }
    var sc = 0.0;
    for (final q in qd) {
      sc += _quadScore(q, im.width, im.height);
    }
    sc /= qd.length;
    if (sc >= 0.55) return _Det(qd, sc);
    if (sc > bs) {
      bs = sc;
      best = qd;
    }
  }
  return _Det(best, best.isEmpty ? 0.0 : bs);
}

// بيفرد الورقة (تعديل منظور) ويحسّنها: يشيل الظلال، يبيّض الخلفية، يغمّق الكتابة
img.Image? _warpAndEnhance(img.Image im, List<double> q) {
  final wq =
      (_dist(q[0], q[1], q[2], q[3]) + _dist(q[4], q[5], q[6], q[7])) / 2;
  final hq =
      (_dist(q[0], q[1], q[4], q[5]) + _dist(q[2], q[3], q[6], q[7])) / 2;
  if (wq < 40 || hq < 40) return null;
  final k = math.min(1.0, 2200.0 / math.max(wq, hq));
  final wo = math.max(8, (wq * k).round());
  final ho = math.max(8, (hq * k).round());

  // قص المنطقة المحيطة بالورقة بس (أسرع كتير) وتصغيرها لو كبيرة
  final xs = [q[0], q[2], q[4], q[6]];
  final ys = [q[1], q[3], q[5], q[7]];
  final cx0 = _ci(xs.reduce(math.min).floor() - 6, 0, im.width - 2);
  final cy0 = _ci(ys.reduce(math.min).floor() - 6, 0, im.height - 2);
  final cx1 = _ci(xs.reduce(math.max).ceil() + 6, cx0 + 2, im.width);
  final cy1 = _ci(ys.reduce(math.max).ceil() + 6, cy0 + 2, im.height);
  final cw = cx1 - cx0, ch = cy1 - cy0;
  var crop = img.copyCrop(im, x: cx0, y: cy0, width: cw, height: ch);
  if (k < 1.0) {
    crop = img.copyResize(
      crop,
      width: math.max(4, (cw * k).round()),
      height: math.max(4, (ch * k).round()),
      interpolation: img.Interpolation.linear,
    );
  }
  final gw = crop.width, gh = crop.height;
  final sx = gw / cw, sy = gh / ch;
  final g = Uint8List(gw * gh);
  for (var y = 0; y < gh; y++) {
    for (var x = 0; x < gw; x++) {
      final p = crop.getPixel(x, y);
      g[y * gw + x] = _ci(
        ((p.r * 299 + p.g * 587 + p.b * 114) ~/ 1000).toInt(),
        0,
        255,
      );
    }
  }
  final tlx = (q[0] - cx0) * sx, tly = (q[1] - cy0) * sy;
  final trx = (q[2] - cx0) * sx, try0 = (q[3] - cy0) * sy;
  final blx = (q[4] - cx0) * sx, bly = (q[5] - cy0) * sy;
  final brx = (q[6] - cx0) * sx, bry = (q[7] - cy0) * sy;

  // فرد المنظور (استيفاء ثنائي بين الأركان الأربعة)
  const inset = 0.0; // preserve the boundary selected by the user
  final og = Uint8List(wo * ho);
  for (var j = 0; j < ho; j++) {
    final v = inset + (1 - 2 * inset) * (j / (ho - 1));
    for (var i = 0; i < wo; i++) {
      final u = inset + (1 - 2 * inset) * (i / (wo - 1));
      final x =
          (1 - v) * ((1 - u) * tlx + u * trx) + v * ((1 - u) * blx + u * brx);
      final y =
          (1 - v) * ((1 - u) * tly + u * try0) + v * ((1 - u) * bly + u * bry);
      final x0 = _ci(x.floor(), 0, gw - 2);
      final y0 = _ci(y.floor(), 0, gh - 2);
      final fx = _cd(x - x0, 0.0, 1.0);
      final fy = _cd(y - y0, 0.0, 1.0);
      final a = g[y0 * gw + x0], b = g[y0 * gw + x0 + 1];
      final c = g[(y0 + 1) * gw + x0], d = g[(y0 + 1) * gw + x0 + 1];
      og[j * wo + i] =
          ((a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy)
              .round();
    }
  }

  // تحسين: نقدّر لون الورقة (أعلى قيمة في كل مربع) ونقسم عليه = شيل الظلال وتبييض الخلفية
  const bs = 12;
  final hb = (ho + bs - 1) ~/ bs, wb = (wo + bs - 1) ~/ bs;
  var bg = List<double>.filled(hb * wb, 0.0);
  for (var by = 0; by < hb; by++) {
    for (var bx = 0; bx < wb; bx++) {
      var mx = 0;
      final y1 = math.min(ho, (by + 1) * bs), x1 = math.min(wo, (bx + 1) * bs);
      for (var y = by * bs; y < y1; y++) {
        for (var x = bx * bs; x < x1; x++) {
          final vv = og[y * wo + x];
          if (vv > mx) mx = vv;
        }
      }
      bg[by * wb + bx] = mx.toDouble();
    }
  }
  for (var pass = 0; pass < 2; pass++) {
    final nbg = List<double>.filled(hb * wb, 0.0);
    for (var by = 0; by < hb; by++) {
      for (var bx = 0; bx < wb; bx++) {
        var sum = 0.0;
        for (var dy = -1; dy <= 1; dy++) {
          for (var dx = -1; dx <= 1; dx++) {
            sum += bg[_ci(by + dy, 0, hb - 1) * wb + _ci(bx + dx, 0, wb - 1)];
          }
        }
        nbg[by * wb + bx] = sum / 9;
      }
    }
    bg = nbg;
  }
  final res = img.Image(width: wo, height: ho);
  for (var y = 0; y < ho; y++) {
    final gy = _cd((y + 0.5) / bs - 0.5, 0.0, (hb - 1).toDouble());
    final by0 = gy.floor();
    final by1 = math.min(hb - 1, by0 + 1);
    final fy = gy - by0;
    for (var x = 0; x < wo; x++) {
      final gx = _cd((x + 0.5) / bs - 0.5, 0.0, (wb - 1).toDouble());
      final bx0 = gx.floor();
      final bx1 = math.min(wb - 1, bx0 + 1);
      final fx = gx - bx0;
      final top = bg[by0 * wb + bx0] * (1 - fx) + bg[by0 * wb + bx1] * fx;
      final bot = bg[by1 * wb + bx0] * (1 - fx) + bg[by1 * wb + bx1] * fx;
      final bgv = top * (1 - fy) + bot * fy;
      final n = _cd(og[y * wo + x] / math.max(bgv, 40.0) * 255.0, 0.0, 255.0);
      // منحنى أغمق للكتابة (gamma) علشان الأرقام تفضل تقيلة وواضحة
      final o = math
          .pow(_cd((n - 30.0) / (240.0 - 30.0), 0.0, 1.0), 1.6)
          .toDouble();
      final c = (o * 255).round();
      res.setPixelRgb(x, y, c, c, c);
    }
  }
  return res;
}

// لو فوق أو تحت الباتش في الصورة كارت/شريط مكتوب فيه الاسم والتاريخ (منفصل عن الورقة بفاصل غامق): نوسّع القص ليشمله
// (بنقرا الصورة الأصلية بس، ومبنكتبش أي حاجة جوه الملف). لو مفيش شريط بيرجّع نفس القص.
// بيرجّع المسافة (نسبة من طول الورقة) اللي لازم نوسّع بيها، أو 0 لو مفيش شريط.
double _captionExtent(img.Image im, List<double> q, bool top) {
  try {
    final hq =
        (_dist(q[0], q[1], q[4], q[5]) + _dist(q[2], q[3], q[6], q[7])) / 2;
    final wq =
        (_dist(q[0], q[1], q[2], q[3]) + _dist(q[4], q[5], q[6], q[7])) / 2;
    if (hq < 150 || wq < 60) return 0;
    // الحافة اللي بندوّر بعدها (e1,e2) والحافة المقابلة لها (o1,o2)
    final e1x = top ? q[0] : q[4], e1y = top ? q[1] : q[5];
    final e2x = top ? q[2] : q[6], e2y = top ? q[3] : q[7];
    final o1x = top ? q[4] : q[0], o1y = top ? q[5] : q[1];
    final o2x = top ? q[6] : q[2], o2y = top ? q[7] : q[3];
    const maxExt = 0.35;
    const steps = 140;
    const cols = 31;
    final prof = <double>[];
    var hitEdge = false;
    for (var k = 0; k <= steps; k++) {
      final t = maxExt * k / steps;
      var sum = 0.0;
      var n = 0;
      var out = false;
      for (var i = 0; i < cols; i++) {
        final u = 0.15 + 0.7 * i / (cols - 1);
        final ex = e1x * (1 - u) + e2x * u, ey = e1y * (1 - u) + e2y * u;
        final ox = o1x * (1 - u) + o2x * u, oy = o1y * (1 - u) + o2y * u;
        final x = ex + (ex - ox) * t, y = ey + (ey - oy) * t;
        if (x < 2 || y < 2 || x > im.width - 3 || y > im.height - 3) {
          out = true;
          break;
        }
        final p = im.getPixel(x.round(), y.round());
        sum += (p.r * 299 + p.g * 587 + p.b * 114) / 1000;
        n++;
      }
      if (out) {
        hitEdge = true;
        break;
      }
      prof.add(sum / n);
    }
    if (prof.length < 10) return 0;
    final lo = prof.reduce(math.min), hi = prof.reduce(math.max);
    if (hi - lo < 50) return 0;
    final mid = (lo + hi) / 2;
    // ورقة (فاتح) -> فاصل غامق -> كارت فاتح -> غامق/نهاية الصورة
    var k1 = 0;
    while (k1 < prof.length && prof[k1] >= mid) k1++;
    if (k1 >= prof.length) return 0;
    var k2 = k1;
    while (k2 < prof.length && prof[k2] < mid) k2++;
    if (k2 >= prof.length) return 0;
    const per = maxExt / steps;
    // سطور الكتابة جوه الكارت (الاسم / التاريخ) متوسط سطوعها بيقل عن الحد فكانت بتتحسب نهاية الكارت:
    // نعدّي أي فجوة غامقة قصيرة (أقل من ~3.5% من طول الورقة) لو بعدها فاتح تاني أو وصلنا لحافة الصورة
    final tolDark = (0.035 / per).round();
    var k3 = k2;
    while (k3 < prof.length) {
      if (prof[k3] >= mid) {
        k3++;
        continue;
      }
      var e = k3;
      while (e < prof.length && prof[e] < mid) e++;
      if (e - k3 <= tolDark && (e < prof.length || hitEdge)) {
        k3 = e;
        continue;
      }
      break;
    }
    if ((k2 - k1) * per > 0.10) return 0; // الفاصل كبير: مش كارت لازق في الباتش
    if ((k3 - k2) * per < 0.03) return 0; // الشريط الفاتح قصير: مش كارت
    if (k3 >= prof.length && !hitEdge) {
      var minInside = 255.0;
      for (var idx = k2; idx < prof.length; idx++) {
        if (prof[idx] < minInside) minInside = prof[idx];
      }
      if (hi - minInside < 25) return 0; // خلفية سادة بدون كتابة
    }
    return per * (math.min(k3, prof.length) - 1) + 0.015;
  } catch (_) {
    return 0;
  }
}

List<double> _extendForCaption(img.Image im, List<double> q) {
  final tb = _captionExtent(im, q, false); // تحت
  final tt = _captionExtent(im, q, true); // فوق
  if (tb <= 0 && tt <= 0) return q;
  final mx = (im.width - 1).toDouble(), my = (im.height - 1).toDouble();
  final r = List<double>.from(q);
  if (tt > 0) {
    // الحافة العليا بتتحرك لفوق (بعيد عن الحافة السفلى)
    r[0] = _cd(q[0] + (q[0] - q[4]) * tt, 0.0, mx);
    r[1] = _cd(q[1] + (q[1] - q[5]) * tt, 0.0, my);
    r[2] = _cd(q[2] + (q[2] - q[6]) * tt, 0.0, mx);
    r[3] = _cd(q[3] + (q[3] - q[7]) * tt, 0.0, my);
  }
  if (tb > 0) {
    r[4] = _cd(q[4] + (q[4] - q[0]) * tb, 0.0, mx);
    r[5] = _cd(q[5] + (q[5] - q[1]) * tb, 0.0, my);
    r[6] = _cd(q[6] + (q[6] - q[2]) * tb, 0.0, mx);
    r[7] = _cd(q[7] + (q[7] - q[3]) * tb, 0.0, my);
  }
  return r;
}

// بتشتغل في Isolate. بترجّع مسارات الصفحات (صفحة لكل باتش). فاضي = استخدم الصورة الأصلية.
List<String> _scanToPages(String src, String base) {
  final cached = <String>[];
  var ci = 0;
  while (File('${base}_$ci.jpg').existsSync()) {
    cached.add('${base}_$ci.jpg');
    ci++;
  }
  if (cached.isNotEmpty) return cached;
  if (File('${base}_none2').existsSync()) return <String>[];
  final out = <String>[];
  try {
    var im = img.decodeImage(File(src).readAsBytesSync());
    if (im != null) {
      im = img.bakeOrientation(im);
      // الترابيزة الفاتحة بتخلّي الكشف الأول يعتبر الصورة كلها ورقة: نجرّب كل الطرق الأول، وبعدين نرجع للصورة كاملة
      final det = _detectBest(im);
      final quads = det.conf >= .55 ? det.quads : <List<double>>[];
      try {
        File('${base}_conf').writeAsStringSync(det.conf.toStringAsFixed(3));
      } catch (_) {}
      for (final q0 in quads) {
        final q = _extendForCaption(im, q0);
        final o = _warpAndEnhance(im, q);
        if (o == null) continue;
        final p = '${base}_${out.length}.jpg';
        File(p).writeAsBytesSync(img.encodeJpg(o, quality: 90));
        out.add(p);
      }
    }
  } catch (_) {}
  if (out.isEmpty) {
    try {
      File('${base}_none2').writeAsStringSync('1');
    } catch (_) {}
  }
  return out;
}

// ───────── القص اليدوي: لكل باتش 4 أركان (نسب 0..1 من الصورة بعد تصحيح الاتجاه) بترتيب tl, tr, bl, br ─────────
// الصورة الواحدة ممكن يبقى فيها أكتر من باتش: بنخزّن قايمة أركان (واحدة لكل باتش)
final String cropStorePath = '$baseDir/.app_crops.json';

Map<String, dynamic> _loadCrops() {
  try {
    return Map<String, dynamic>.from(
      jsonDecode(File(cropStorePath).readAsStringSync()) as Map,
    );
  } catch (_) {
    return <String, dynamic>{};
  }
}

final Map<String, String> _sourceSignatures = {};
String sourceIdentity(String path) {
  try {
    final f = File(path), st = f.statSync();
    final ck = '$path:${st.size}:${st.modified.microsecondsSinceEpoch}';
    final cached = _sourceSignatures[ck];
    if (cached != null) return cached;
    var hash = 2166136261;
    final r = f.openSync();
    try {
      for (final off in <int>{
        0,
        math.max(0, st.size ~/ 2 - 256),
        math.max(0, st.size - 512),
      }) {
        r.setPositionSync(off);
        for (final b in r.readSync(math.min(512, st.size - off))) {
          hash = ((hash ^ b) * 16777619) & 0xffffffff;
        }
      }
    } finally {
      r.closeSync();
    }
    final id = '${st.size}:$hash';
    if (_sourceSignatures.length > 512) _sourceSignatures.clear();
    return _sourceSignatures[ck] = id;
  } catch (_) {
    return '';
  }
}

dynamic _cropValueForPath(String path, Map<String, dynamic> store) {
  final id = sourceIdentity(path),
      bound = store['path:$path'],
      named = store[baseName(path)];
  if (bound is Map && bound['source'] == id) return bound;
  if (named is Map &&
      named['source'] == id &&
      (named['path'] == null || named['path'] == path))
    return named;
  final shared = store['image:$id'];
  if (shared is Map) {
    final other = shared['path'];
    final liveCopy =
        other is String &&
        other != path &&
        File(other).existsSync() &&
        sourceIdentity(other) == id;
    if (!liveCopy) return shared;
  } else if (shared != null)
    return shared;
  if (bound != null) return bound;
  if (named != null &&
      (named is! Map || named['path'] == null || named['path'] == path))
    return named;
  return null;
}

// A full byte comparison is used at replacement, not a timestamp or sampled hash.
bool sameReceiptFileBytes(String a, String b) {
  RandomAccessFile? x, y;
  try {
    if (a == b) return File(a).existsSync();
    if (!File(a).existsSync() || !File(b).existsSync()) return false;
    x = File(a).openSync();
    y = File(b).openSync();
    if (x.lengthSync() != y.lengthSync()) return false;
    while (true) {
      final p = x.readSync(65536), q = y.readSync(65536);
      if (p.length != q.length) return false;
      if (p.isEmpty) return true;
      for (var i = 0; i < p.length; i++) {
        if (p[i] != q[i]) return false;
      }
    }
  } catch (_) {
    return false;
  } finally {
    try {
      x?.closeSync();
    } catch (_) {}
    try {
      y?.closeSync();
    } catch (_) {}
  }
}

void bindMovedCropRecord(
  Map raw,
  String path, {
  Map<String, String> names = const {},
}) {
  try {
    if (raw['source'] != sourceIdentity(path)) return;
    final m = _loadCrops();
    final v = Map<String, dynamic>.from(raw)
      ..['path'] = path
      ..['modified'] = File(path).statSync().modified.microsecondsSinceEpoch;
    if (v['merges'] is List)
      v['merges'] = [
        for (final n in v['merges']) names[n.toString()] ?? n.toString(),
      ];
    m[baseName(path)] = v;
    m['path:$path'] = v;
    m['image:${v['source']}'] = v;
    final f = File('$cropStorePath.tmp')..createSync(recursive: true);
    f.writeAsStringSync(jsonEncode(m), flush: true);
    f.renameSync(cropStorePath);
    cropRev.value++;
  } catch (_) {}
}

Map? recoverableCropRecord(String path) {
  try {
    final raw = _cropValueForPath(path, _loadCrops());
    if (raw is Map &&
        raw['source'] == sourceIdentity(path) &&
        raw['v'] == kCropVersion &&
        raw['mode'] == 'manual' &&
        _readCropQuads(raw['quads']) != null)
      return raw;
  } catch (_) {}
  return null;
}

List<String> recoverableManualPages(String path) {
  final raw = recoverableCropRecord(path);
  if (raw == null || raw['pages'] is! List) return [];
  final out = <String>[];
  for (final v in raw['pages']) {
    if (v is! Map || v['path'] is! String) return [];
    final p = v['path'] as String;
    if (!_savedScanFile(p) ||
        sourceIdentity(p) != v['identity'] ||
        File(p).statSync().modified.microsecondsSinceEpoch != v['modified'])
      return [];
    out.add(p);
  }
  return out.length == _readCropQuads(raw['quads'])!.length ? out : <String>[];
}

bool restoreSavedManualSelection(String path) {
  final raw = recoverableCropRecord(path), pages = recoverableManualPages(path);
  if (raw == null || pages.isEmpty) return false;
  return saveCrop(
    path,
    _readCropQuads(raw['quads']),
    pages: pages,
    mergeNames: raw['merges'] is List
        ? [for (final n in raw['merges']) n.toString()]
        : <String>[],
    turns: (raw['turns'] as int?) ?? 0,
  );
}

List<double>? orderManualCropPoints(List<Offset> points) {
  if (points.length != 4 ||
      points.any(
        (p) =>
            !p.dx.isFinite ||
            !p.dy.isFinite ||
            p.dx < 0 ||
            p.dx > 1 ||
            p.dy < 0 ||
            p.dy > 1,
      ))
    return null;
  for (var i = 0; i < 4; i++)
    for (var j = i + 1; j < 4; j++)
      if ((points[i] - points[j]).distance < .02) return null;
  final cx = points.fold<double>(0, (a, p) => a + p.dx) / 4,
      cy = points.fold<double>(0, (a, p) => a + p.dy) / 4;
  final p = List<Offset>.from(points)
    ..sort(
      (a, b) => math
          .atan2(a.dy - cy, a.dx - cx)
          .compareTo(math.atan2(b.dy - cy, b.dx - cx)),
    );
  for (var i = 0; i < 4; i++) {
    final a = p[i], b = p[(i + 1) % 4], c = p[(i + 2) % 4];
    if ((b.dx - a.dx) * (c.dy - b.dy) - (b.dy - a.dy) * (c.dx - b.dx) <= .00001)
      return null;
  }
  var start = 0;
  for (var i = 1; i < 4; i++)
    if (p[i].dx + p[i].dy < p[start].dx + p[start].dy) start = i;
  final v = [for (var i = 0; i < 4; i++) p[(start + i) % 4]];
  final q = <double>[
    v[0].dx,
    v[0].dy,
    v[1].dx,
    v[1].dy,
    v[3].dx,
    v[3].dy,
    v[2].dx,
    v[2].dy,
  ];
  return safeCropQuad(q, 1, 1) ? q : null;
}

Map? cropRecord(String path) {
  final store = _loadCrops(), id = sourceIdentity(path);
  final v = _cropValueForPath(path, store);
  if (v is Map &&
      v['source'] == id &&
      v['v'] == kCropVersion &&
      v['modified'] == File(path).statSync().modified.microsecondsSinceEpoch)
    return v;
  return null;
}

bool fullOriginalOf(String path) => cropRecord(path)?['mode'] == 'original';
bool cropNeedsReview(String path) {
  final v = _loadCrops()[baseName(path)];
  return v != null && cropRecord(path) == null;
}

List<List<double>>? _readCropQuads(dynamic v) {
  if (v is! List || v.isEmpty) return null;
  try {
    final list = v.first is num ? [v] : v;
    final out = <List<double>>[];
    for (final a in list) {
      if (a is! List) return null;
      final q = [for (final x in a) (x as num).toDouble()];
      if (!safeCropQuad(q, 1, 1)) return null;
      out.add(q);
    }
    return out.isEmpty ? null : out;
  } catch (_) {
    return null;
  }
}

List<List<double>>? cropOf(String path) =>
    _readCropQuads(cropRecord(path)?['quads']);
bool saveCrop(
  String path,
  List<List<double>>? qs, {
  bool original = false,
  List<String>? pages,
  List<String>? mergeNames,
  int turns = 0,
}) {
  try {
    final m = _loadCrops();
    if (qs == null && !original) {
      m.remove(baseName(path));
      m.remove('image:${sourceIdentity(path)}');
      m.remove('path:$path');
    } else {
      if (qs != null && _readCropQuads(qs) == null) return false;
      final outputs = <Map<String, dynamic>>[];
      if (pages != null) {
        if (qs == null || pages.length != qs.length) return false;
        for (final p in pages) {
          if (!_savedScanFile(p)) return false;
          outputs.add({
            'path': p,
            'identity': sourceIdentity(p),
            'modified': File(p).statSync().modified.microsecondsSinceEpoch,
          });
        }
      }
      m[baseName(path)] = {
        'v': kCropVersion,
        'source': sourceIdentity(path),
        'modified': File(path).statSync().modified.microsecondsSinceEpoch,
        'mode': original ? 'original' : 'manual',
        'turns': turns % 4,
        'path': path,
        if (mergeNames != null) 'merges': List<String>.from(mergeNames),
        'quads': qs,
        if (pages != null) 'pages': outputs,
      };
      m['image:${sourceIdentity(path)}'] = m[baseName(path)];
      m['path:$path'] = m[baseName(path)];
    }
    final f = File('$cropStorePath.tmp')..createSync(recursive: true);
    f.writeAsStringSync(jsonEncode(m), flush: true);
    f.renameSync(cropStorePath);
    cropRev.value++;
    return true;
  } catch (_) {
    return false;
  }
}

// A selected image is read-only. Only the review's explicit manual-save action
// may create scan pixels. Missing manual results are never silently rebuilt.
class PdfImageSelection {
  final List<String> pages;
  final bool manual;
  final String? issue;
  const PdfImageSelection(this.pages, {this.manual = false, this.issue});
  bool get needsChoice => issue != null;
}

bool _savedScanFile(String p) {
  RandomAccessFile? file;
  try {
    if (p.split(Platform.pathSeparator).contains('..')) return false;
    if (!p.startsWith('$baseDir/.manual_scans/') &&
        !p.startsWith('$baseDir/.scans/') &&
        !p.startsWith('$oldBaseDir/.manual_scans/') &&
        !p.startsWith('$oldBaseDir/.scans/'))
      return false;
    if (FileSystemEntity.typeSync(p, followLinks: false) !=
        FileSystemEntityType.file)
      return false;
    file = File(p).openSync();
    final length = file.lengthSync();
    if (length < 4) return false;
    final header = file.readSync(math.min(length, 65536));
    file.setPositionSync(length - 2);
    final end = file.readSync(2);
    return end.length == 2 &&
        end[0] == 255 &&
        end[1] == 217 &&
        _jpegSize(header) != null;
  } catch (_) {
    return false;
  } finally {
    try {
      file?.closeSync();
    } catch (_) {}
  }
}

void _rememberCropSourceAlias(
  String path,
  Map raw,
  Map<String, dynamic> store,
) {
  if (store['path:$path'] is Map &&
      (store['path:$path'] as Map)['source'] == raw['source'])
    return;
  try {
    final value = Map<String, dynamic>.from(raw)..['path'] = path;
    store['path:$path'] = value;
    store['image:${raw['source']}'] = value;
    store[baseName(path)] = value;
    final f = File('$cropStorePath.tmp')..createSync(recursive: true);
    f.writeAsStringSync(jsonEncode(store), flush: true);
    f.renameSync(cropStorePath);
  } catch (_) {
    // Reading a valid saved image remains possible if alias bookkeeping fails.
  }
}

// v106: الصورة اللي تتقرا (OCR): نتيجة السكنر اليدوي المحفوظة لو فيه (صفحة واحدة)، وإلا الصورة المستلمة.
// «الصورة المستلمة» والـ PDF ومراحل الباتش زي ما هي، ده بيغيّر بس الصورة اللي المبلغ بيتقرا منها.
String ocrImageOf(String path, {Map<String, dynamic>? store}) {
  try {
    final sel = pdfImageSelection(path, store: store);
    if (sel.manual && !sel.needsChoice && sel.pages.length == 1) {
      final e = sel.pages.first;
      if (e != path && File(e).existsSync()) return e;
    }
  } catch (_) {}
  return path;
}

class EditedBatchRead {
  final Analysis a;
  final double? alt;
  final bool batchClosed, reprint;
  EditedBatchRead(this.a, this.alt, this.batchClosed, this.reprint);
}

// v106: قراءة باتش من صورة (نفس قراءة الفحص بالظبط: قراءة + قراءة محسّنة لو محتاجة)
Future<EditedBatchRead> readBatchImage(
  String img,
  TextRecognizer rec,
  String enhPath,
) async {
  final res = await rec.processImage(InputImage.fromFilePath(img));
  final a = analyzeLines(toLines(res));
  double? alt;
  var bc = _hasBatchClosedText(res.text);
  var rp = RegExp(
    r'REPRINT|SUMMARY|DUPLICATE',
    caseSensitive: false,
  ).hasMatch(res.text.toUpperCase());
  if (_needSecondRead(a, res.text, rp)) {
    try {
      await enhanceImageAsync(img, enhPath);
      final res2 = await rec.processImage(InputImage.fromFilePath(enhPath));
      final a2 = analyzeLines(toLines(res2));
      if (_hasBatchClosedText(res2.text)) bc = true;
      if (RegExp(
        r'REPRINT|SUMMARY|DUPLICATE',
        caseSensitive: false,
      ).hasMatch(res2.text.toUpperCase())) {
        rp = true;
      }
      alt = mergeSecondRead(a, a2);
    } catch (_) {}
  }
  return EditedBatchRead(a, alt, bc, rp);
}

// v106: نتيجة قراءة الصورة المتعدلة بتتحط على الباتش (الماكينة بتتغير بس لو اتقرت ترمنل معروف)
void applyEditedRead(ReceiptItem it, EditedBatchRead er) {
  final a = er.a;
  if (a.tid != null && terminals.containsKey(a.tid)) {
    it.tid = a.tid;
    it.orderNum = terminals[a.tid]!.orderNum;
    it.row = a.row;
    it.unitName = a.unitName;
    it.how = a.how;
  }
  it.amount = a.val;
  it.batches = a.batches;
  it.ok = a.ok;
  it.alt = er.alt;
  it.txn = a.txn;
  it.cands = a.cands;
  it.multiNote = a.multiNote;
  it.nearNote = a.nearNote;
  it.date = a.date ?? it.date;
  it.reprintSummary = er.reprint;
  it.missingBatchClosed = !er.batchClosed;
}

PdfImageSelection pdfImageSelection(
  String path, {
  Map<String, dynamic>? store,
}) {
  try {
    if (!File(path).existsSync()) {
      return const PdfImageSelection(
        [],
        issue: 'الصورة المستلمة مش موجودة. رجّعها قبل تجهيز الـ PDF.',
      );
    }
    final m = store ?? _loadCrops(), id = sourceIdentity(path);
    final raw = _cropValueForPath(path, m);
    if (raw == null) return PdfImageSelection([path]);
    final manual =
        raw is List ||
        (raw is Map && (raw['mode'] == 'manual' || raw['quads'] != null));
    if (!manual) return PdfImageSelection([path]);
    if (raw is! Map ||
        raw['source'] != id ||
        raw['v'] != kCropVersion ||
        raw['modified'] !=
            File(path).statSync().modified.microsecondsSinceEpoch) {
      return const PdfImageSelection(
        [],
        manual: true,
        issue: 'اختيار سكنر يدوي قديم أو الصورة اتغيّرت. اختار الأصل أو اعمل سكنر يدوي من جديد.',
      );
    }
    final qs = _readCropQuads(raw['quads']);
    if (qs == null) {
      return const PdfImageSelection(
        [],
        manual: true,
        issue: 'حدود السكنر المحفوظة مش صالحة. اختار الأصل أو اعمل سكنر يدوي.',
      );
    }
    _rememberCropSourceAlias(path, raw, m);
    final stored = raw['pages'];
    if (stored is List) {
      final pages = <String>[];
      for (final v in stored) {
        if (v is! Map || v['path'] is! String || v['identity'] is! String)
          break;
        final p = v['path'] as String;
        if (!_savedScanFile(p) ||
            sourceIdentity(p) != v['identity'] ||
            File(p).statSync().modified.microsecondsSinceEpoch != v['modified'])
          break;
        pages.add(p);
      }
      if (pages.length == qs.length && pages.length == stored.length) {
        return PdfImageSelection(pages, manual: true);
      }
    } else {
      // Read an existing legacy MANUAL cache only. Never call its generator.
      final st = File(path).statSync();
      final safe = baseName(path).replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '_');
      final tag =
          'm9_${qs.expand((q) => q).map((v) => (v * 10000).round()).join('_').hashCode.toUnsigned(32)}';
      final base =
          '$baseDir/.scans/${tag}_${safe}_${st.size}_${st.modified.millisecondsSinceEpoch}';
      final pages = [for (var i = 0; i < qs.length; i++) '${base}_$i.jpg'];
      if (pages.every(_savedScanFile))
        return PdfImageSelection(pages, manual: true);
    }
    return const PdfImageSelection(
      [],
      manual: true,
      issue: 'نتيجة السكنر اليدوي المحفوظة مفقودة أو اتغيّرت. اختار الأصل أو أعد السكنر بالزر.',
    );
  } catch (_) {
    return const PdfImageSelection(
      [],
      issue: 'تعذّر قراءة اختيار الصورة. راجعه قبل تجهيز الـ PDF.',
    );
  }
}

List<ReceiptItem> pendingPdfImageChoices(Iterable<ReceiptItem> items) {
  final store = _loadCrops();
  return [
    for (final r in items)
      if (pdfImageSelection(r.path, store: store).needsChoice) r,
  ];
}

List<String> selectedPdfPages(String path) {
  final selected = pdfImageSelection(path);
  if (selected.needsChoice) {
    throw StateError('${baseName(path)}: ${selected.issue}');
  }
  return selected.pages;
}

// بيتغير لما قص يدوي يتحفظ علشان الصور المصغرة تتحدّث
final ValueNotifier<int> cropRev = ValueNotifier<int>(0);
final Map<String, String> _thumbMemo = <String, String>{};
Future<void> _thumbLock =
    Future<void>.value(); // بنحسب مصغرة واحدة في كل مرة علشان الأجهزة القديمة

// صورة مصغرة للباتش بعد القص (نفس الصفحة اللي بتدخل الـ PDF). لحد ما تجهز بتعرض الصورة الأصلية.
class _ReceiptThumb extends StatefulWidget {
  final String path;
  final bool load; // false أثناء الفحص علشان ما نزاحمش المعالجة
  final double size;
  const _ReceiptThumb({
    super.key,
    required this.path,
    this.load = true,
    this.size = 44,
  });

  @override
  State<_ReceiptThumb> createState() => _ReceiptThumbState();
}

class _ReceiptThumbState extends State<_ReceiptThumb> {
  String? _crop;
  int _gen = 0;

  @override
  void initState() {
    super.initState();
    cropRev.addListener(_load);
    _load();
  }

  @override
  void didUpdateWidget(covariant _ReceiptThumb old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) {
      _crop = null;
      _load();
    } else if (widget.load && !old.load) {
      _load();
    }
  }

  @override
  void dispose() {
    cropRev.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    if (!widget.load) return;
    final gen = ++_gen;
    final p = widget.path;
    String? res;
    try {
      final f = File(p);
      if (!f.existsSync()) return;
      final st = f.statSync();
      final key =
          '$p|${st.size}|${st.modified.millisecondsSinceEpoch}|${cropRev.value}|${jsonEncode(cropRecord(p))}';
      res = _thumbMemo[key];
      if (res != null && !File(res).existsSync()) res = null;
      if (res == null) {
        final prev = _thumbLock;
        final done = Completer<void>();
        _thumbLock = done.future;
        try {
          await prev;
          if (!mounted || gen != _gen) return;
          final selected = pdfImageSelection(p);
          final l = selected.needsChoice ? <String>[] : selected.pages;
          if (l.isNotEmpty) {
            res = l.first;
            _thumbMemo[key] = res;
          }
        } finally {
          done.complete();
        }
      }
    } catch (_) {}
    if (!mounted || gen != _gen) return;
    if (res != _crop) setState(() => _crop = res);
  }

  @override
  Widget build(BuildContext context) {
    final sz = widget.size;
    return SizedBox(
      width: sz,
      height: sz,
      child: Image.file(
        File(_crop ?? widget.path),
        key: ValueKey(_crop ?? widget.path),
        width: sz,
        height: sz,
        cacheWidth: (sz * 3).round(),
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
        gaplessPlayback: true,
        errorBuilder: (_, __, ___) =>
            Icon(Icons.image_not_supported_outlined, size: sz * 0.5),
      ),
    );
  }
}

// ───────── ضم باتش من صورة تانية: الصورة "المضيفة" بتاخد صور تانية جنبها في نفس صفحة الـ PDF ─────────
// (الحسابات مبتتغيرش: كل صورة بمبلغها، الضم بيأثر على شكل الـ PDF بس)
final String mergeStorePath = '$baseDir/.app_merge.json';

Map<String, dynamic> _loadMerges() {
  var result = <String, dynamic>{};
  try {
    result = Map<String, dynamic>.from(
      jsonDecode(File(mergeStorePath).readAsStringSync()) as Map,
    );
  } catch (_) {}
  final crops = _loadCrops();
  final paths = {
    for (final v in crops.values)
      if (v is Map && v['path'] is String) v['path'] as String,
  };
  for (final path in paths) {
    final raw = _cropValueForPath(path, crops);
    if (raw is! Map || raw['merges'] is! List) continue;
    final name = baseName(path);
    if (!File(path).existsSync() ||
        raw['source'] != sourceIdentity(path) ||
        raw['v'] != kCropVersion ||
        raw['modified'] !=
            File(path).statSync().modified.microsecondsSinceEpoch)
      result.remove(name);
    else if ((raw['merges'] as List).isEmpty)
      result.remove(name);
    else
      result[name] = List.from(raw['merges']);
  }
  return result;
}

List<String> mergeOf(String path) {
  final m = _loadCrops();
  final raw = _cropValueForPath(path, m);
  if (raw is Map && raw['merges'] is List) {
    final valid = cropRecord(path);
    return valid == null
        ? <String>[]
        : [for (final n in raw['merges']) n.toString()];
  }
  final v = _loadMerges()[baseName(path)];
  return v is List ? [for (final e in v) e.toString()] : <String>[];
}

// لو الصورة دي مضمومة لصورة تانية: بيرجّع اسم المضيفة
String? mergedInto(String path) {
  final n = baseName(path);
  for (final e in _loadMerges().entries) {
    final v = e.value;
    if (v is List && v.map((x) => x.toString()).contains(n)) return e.key;
  }
  return null;
}

void saveMerge(String path, List<String>? names) {
  try {
    final m = _loadMerges();
    if (names == null || names.isEmpty) {
      m.remove(baseName(path));
    } else {
      m[baseName(path)] = names;
    }
    File(mergeStorePath)
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(m));
  } catch (_) {}
}

class MergeCand {
  final String path, label, sub;
  const MergeCand(this.path, this.label, this.sub);
}

class CropResult {
  final List<List<double>>? quads; // null + clear = مسح القص اليدوي
  final List<String> merged; // أسماء ملفات الصور المضمومة
  final bool clear;
  final int turns;
  const CropResult(
    this.quads,
    this.merged, {
    this.clear = false,
    this.turns = 0,
  });
}

// شمال لليمين (زي ترتيب الباتشات في الـ PDF)
List<List<double>> _sortQuads(List<List<double>> qs) {
  final l = qs.map((q) => List<double>.from(q)).toList();
  double cx(List<double> q) => (q[0] + q[2] + q[4] + q[6]) / 4;
  double cy(List<double> q) => (q[1] + q[3] + q[5] + q[7]) / 4;
  l.sort((a, b) {
    final c = cx(a).compareTo(cx(b));
    return c != 0 ? c : cy(a).compareTo(cy(b));
  });
  return l;
}

// بتشتغل في Isolate: قص يدوي بالأركان اللي المستخدم حددها (صفحة لكل باتش)
List<String> _scanManual(
  String src,
  String base,
  List<List<double>> qs, [
  int turns = 0,
]) {
  try {
    final cached = <String>[];
    while (File('${base}_${cached.length}.jpg').existsSync()) {
      cached.add('${base}_${cached.length}.jpg');
    }
    if (cached.length == qs.length) return cached;
    var im = img.decodeImage(File(src).readAsBytesSync());
    if (im == null) return <String>[];
    im = img.bakeOrientation(im);
    if (turns % 4 != 0) im = img.copyRotate(im, angle: (turns % 4) * 90);
    final w = im.width.toDouble(), h = im.height.toDouble();
    final out = <String>[];
    for (var k = 0; k < qs.length; k++) {
      final q = qs[k];
      final px = <double>[
        for (var i = 0; i < 8; i++) q[i] * (i.isEven ? w : h),
      ];
      final o = _warpAndEnhance(im, px);
      if (o == null) continue;
      final p = '${base}_${out.length}.jpg';
      File(p).writeAsBytesSync(img.encodeJpg(o, quality: 90));
      out.add(p);
    }
    return out;
  } catch (_) {
    return <String>[];
  }
}

// بتشتغل في Isolate: نسخة معاينة مصغّرة للصورة + الأركان (المحفوظة أو التلقائية)
Map<String, dynamic> _prepCrop(
  String src,
  String dst,
  List<List<double>>? saved,
) {
  var im = img.decodeImage(File(src).readAsBytesSync());
  if (im == null) throw Exception('decode failed');
  im = img.bakeOrientation(im);
  final k = math.min(1.0, 1600.0 / math.max(im.width, im.height));
  if (k < 1.0) {
    im = img.copyResize(
      im,
      width: (im.width * k).round(),
      height: (im.height * k).round(),
      interpolation: img.Interpolation.linear,
    );
  }
  File(dst).writeAsBytesSync(img.encodeJpg(im, quality: 88));
  List<List<double>>? qs = saved;
  var auto = false;
  var conf = 1.0;
  if (qs == null) {
    try {
      final det = _detectBest(im);
      conf = det.conf;
      final quads = det.conf >= .55 ? det.quads : <List<double>>[];
      if (quads.isNotEmpty) {
        final iw0 = im.width, ih0 = im.height;
        qs = <List<double>>[
          for (final a in quads)
            [
              for (var i = 0; i < 8; i++)
                _cd(a[i] / (i.isEven ? iw0 : ih0), 0.0, 1.0),
            ],
        ];
        auto = true;
      }
    } catch (_) {}
  }
  qs ??= <List<double>>[List<double>.from(kFullQuad)];
  return <String, dynamic>{
    'w': im.width,
    'h': im.height,
    'qs': qs,
    'auto': auto,
    'conf': conf,
  };
}

// بتشتغل في Isolate: المعاينة الحية للقص (نفس دالة الفرد والتحسين اللي بتتستخدم في الـ PDF)
List<Uint8List> _warpPreview(String path, List<List<double>> qs) {
  final res = <Uint8List>[];
  try {
    final im = img.decodeJpg(File(path).readAsBytesSync());
    if (im == null) return res;
    final w = im.width.toDouble(), h = im.height.toDouble();
    for (final q in qs) {
      final px = <double>[
        for (var i = 0; i < 8; i++) q[i] * (i.isEven ? w : h),
      ];
      final o = _warpAndEnhance(im, px);
      if (o != null) res.add(Uint8List.fromList(img.encodeJpg(o, quality: 85)));
    }
  } catch (_) {}
  return res;
}

Future<Map<String, dynamic>> prepCropAsync(
  String src,
  String dst,
  List<List<double>>? saved,
) => Isolate.run(() => _prepCrop(src, dst, saved));

Future<List<Uint8List>> warpPreviewAsync(String path, List<List<double>> qs) =>
    Isolate.run(() => _warpPreview(path, qs));

final Map<String, double> autoConf =
    <String, double>{}; // ثقة القص التلقائي لكل صورة (0..1)

int _manualScanSerial = 0;
Future<List<String>> scanReceiptAsync(
  String src, {
  List<List<double>>? manual,
  bool userRequested = false,
  int turns = 0,
}) async {
  if (!userRequested) {
    final selected = pdfImageSelection(src);
    return selected.needsChoice ? <String>[] : selected.pages;
  }
  if (manual == null || _readCropQuads(manual) == null) {
    throw ArgumentError('السكنر اليدوي محتاج حدود صالحة يختارها المستخدم.');
  }
  final before = sourceIdentity(src);
  final modified = File(src).statSync().modified.microsecondsSinceEpoch;
  Directory('$baseDir/.manual_scans').createSync(recursive: true);
  final safe = baseName(src).replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '_');
  final base =
      '$baseDir/.manual_scans/m10_${DateTime.now().microsecondsSinceEpoch}_${++_manualScanSerial}_$safe';
  final pages = await Isolate.run(() => _scanManual(src, base, manual, turns));
  if (pages.length != manual.length ||
      !pages.every(_savedScanFile) ||
      sourceIdentity(src) != before ||
      File(src).statSync().modified.microsecondsSinceEpoch != modified) {
    for (final p in pages) {
      try {
        File(p).deleteSync();
      } catch (_) {}
    }
    throw StateError(
      'السكنر اليدوي ما اكتملش أو الصورة اتغيّرت. الاختيار السابق لسه محفوظ.',
    );
  }
  return pages;
}

// ───────────────── ملء القالب مباشرة جوه ملف الـ xlsx (من غير ما نبوّظ التنسيق) ─────────────────
Future<List<int>?> loadTemplateBytes() async {
  try {
    final exact = File('$baseDir/الاسكندريه 00.xlsx');
    if (exact.existsSync()) return exact.readAsBytesSync();
    final d = Directory(baseDir);
    if (d.existsSync()) {
      for (final e in d.listSync().whereType<File>()) {
        final n = baseName(e.path);
        if (n.toLowerCase().endsWith('.xlsx') &&
            n.contains('00') &&
            !n.startsWith('~') &&
            !n.startsWith('.')) {
          return e.readAsBytesSync();
        }
      }
    }
  } catch (_) {}
  try {
    final data = await rootBundle.load('assets/template.xlsx');
    return data.buffer.asUint8List();
  } catch (_) {}
  return null;
}

String _firstSheetPath(Archive arc) {
  String? text(String n) {
    for (final f in arc.files) {
      if (f.name == n)
        return utf8.decode(f.content as List<int>, allowMalformed: true);
    }
    return null;
  }

  final wb = text('xl/workbook.xml');
  final rels = text('xl/_rels/workbook.xml.rels');
  if (wb != null && rels != null) {
    final sm = RegExp(r'<sheet\b[^>]*?r:id="([^"]+)"').firstMatch(wb);
    if (sm != null) {
      for (final m in RegExp(r'<Relationship\b[^>]*>').allMatches(rels)) {
        final tag = m.group(0)!;
        if (tag.contains('Id="${sm.group(1)}"')) {
          final t = RegExp(r'Target="([^"]+)"').firstMatch(tag)?.group(1);
          if (t != null) return t.startsWith('/') ? t.substring(1) : 'xl/$t';
        }
      }
    }
  }
  return 'xl/worksheets/sheet1.xml';
}

final RegExp _cellRe = RegExp(r'<c\b[^>]*?/>|<c\b[^>]*?>.*?</c>', dotAll: true);

int _colNum(String c) {
  var n = 0;
  for (final ch in c.codeUnits) {
    n = n * 26 + (ch - 64);
  }
  return n;
}

RegExpMatch? _findRow(String xml, int row) => RegExp(
  '<row\\b[^>]*\\br="$row"[^>]*?(?:/>|>.*?</row>)',
  dotAll: true,
).firstMatch(xml);

double _readNum(String xml, String col, int row) {
  final rm = _findRow(xml, row);
  if (rm == null) return 0.0;
  for (final m in _cellRe.allMatches(rm.group(0)!)) {
    final cell = m.group(0)!;
    final open = RegExp(r'<c\b[^>]*?>').firstMatch(cell)!.group(0)!;
    final r = RegExp(r'\br="([A-Z]+)\d+"').firstMatch(open);
    if (r == null || r.group(1) != col) continue;
    final t = RegExp(r'\bt="([^"]+)"').firstMatch(open)?.group(1);
    if (t != null && t != 'n') return 0.0;
    final v = RegExp(r'<v>([^<]*)</v>').firstMatch(cell)?.group(1);
    return double.tryParse(v ?? '') ?? 0.0;
  }
  return 0.0;
}

// بيكتب خلية واحدة محافظ على الـ style بتاعها. build(style, oldFormulaElement) -> xml الخلية
String _setCell(
  String xml,
  String col,
  int row,
  String Function(String ref, String? style, String? formula) build,
) {
  final rm = _findRow(xml, row);
  if (rm == null) throw Exception('row $row missing');
  var rowXml = rm.group(0)!;
  final ref = '$col$row';
  final target = _colNum(col);
  RegExpMatch? existing, before;
  for (final m in _cellRe.allMatches(rowXml)) {
    final cell = m.group(0)!;
    final open = RegExp(r'<c\b[^>]*?>').firstMatch(cell)!.group(0)!;
    final r = RegExp(r'\br="([A-Z]+)\d+"').firstMatch(open);
    if (r == null) continue;
    final cn = _colNum(r.group(1)!);
    if (cn == target) {
      existing = m;
      break;
    }
    if (cn > target && before == null) before = m;
  }
  String? style, formula;
  if (existing != null) {
    final cell = existing.group(0)!;
    final open = RegExp(r'<c\b[^>]*?>').firstMatch(cell)!.group(0)!;
    style = RegExp(r'\bs="(\d+)"').firstMatch(open)?.group(1);
    formula = RegExp(
      r'<f\b[^>]*?(?:/>|>.*?</f>)',
      dotAll: true,
    ).firstMatch(cell)?.group(0);
  }
  final newCell = build(ref, style, formula);
  if (existing != null) {
    rowXml = rowXml.replaceRange(existing.start, existing.end, newCell);
  } else if (before != null) {
    rowXml = rowXml.replaceRange(before.start, before.start, newCell);
  } else if (rowXml.endsWith('/>')) {
    rowXml = '${rowXml.substring(0, rowXml.length - 2)}>$newCell</row>';
  } else {
    final i = rowXml.lastIndexOf('</row>');
    rowXml = rowXml.replaceRange(i, i, newCell);
  }
  return xml.replaceRange(rm.start, rm.end, rowXml);
}

List<int> fillTemplate(
  List<int> bytes,
  Map<int, double> totals,
  Map<int, int> counts,
) {
  final arc = ZipDecoder().decodeBytes(bytes);
  final sheetPath = _firstSheetPath(arc);
  final out = Archive();
  var found = false;
  for (final f in arc.files) {
    if (!f.isFile) continue;
    final c = f.content as List<int>;
    if (f.name == sheetPath) {
      found = true;
      var xml = utf8.decode(c, allowMalformed: true);
      for (var r = 2; r <= 11; r++) {
        final tot = round2(totals[r] ?? 0.0);
        // عمود C (POS Count): عدد الأجهزة اللي اشتغلت فعلاً في الوحدة (مش عدد الباتشات)
        final cnt = counts[r] ?? 0;
        xml = _setCell(
          xml,
          'C',
          r,
          (ref, st, f0) =>
              '<c r="$ref"${st != null ? ' s="$st"' : ''}><v>$cnt</v></c>',
        );
        xml = _setCell(
          xml,
          'D',
          r,
          (ref, st, f0) =>
              '<c r="$ref"${st != null ? ' s="$st"' : ''}><v>$tot</v></c>',
        );
        final cash = _readNum(xml, 'E', r);
        final total = round2(tot + cash);
        xml = _setCell(
          xml,
          'F',
          r,
          (ref, st, f0) =>
              '<c r="$ref"${st != null ? ' s="$st"' : ''}>'
              '${f0 ?? '<f>D$r+IF(ISBLANK(E$r),0,E$r)</f>'}<v>$total</v></c>',
        );
      }
      final b = utf8.encode(xml);
      out.addFile(ArchiveFile(f.name, b.length, b));
    } else {
      out.addFile(ArchiveFile(f.name, c.length, c));
    }
  }
  if (!found) throw Exception('sheet not found: $sheetPath');
  final enc = ZipEncoder().encode(out);
  if (enc == null) throw Exception('zip encode failed');
  return enc;
}

// ───────────────── v110: تقرير آخر اليوم (زيادة وعجز) + إشعار «الماكينة تمام» ─────────────────
// الزيادة/العجز = مجموع الباتشات − السيستم (موجب = زيادة، سالب = عجز) بنفس إشارة فرق السيستم في الكروت.
String dayDiffWord(double d) {
  final r = round2(d);
  if (r == 0) return 'مظبوط';
  return r > 0
      ? 'زيادة ${r.toStringAsFixed(2)}'
      : 'عجز ${(-r).toStringAsFixed(2)}';
}

// ماكينة واحدة في يوم التقفيل: مجموع باتشاتها ومبلغ السيستم بتاعها
class MachineDayIn {
  final int orderNum;
  final int row; // صف الوحدة في القالب (2..11)
  final String label; // «أبيس 1»
  final double batch; // مجموع الباتشات اللي بتتحسب
  final bool hasBatch;
  final bool hasSys;
  final double? sysAmount; // null = صورة السيستم موجودة بس المبلغ محتاج مراجعة
  const MachineDayIn({
    required this.orderNum,
    required this.row,
    required this.label,
    required this.batch,
    required this.hasBatch,
    required this.hasSys,
    this.sysAmount,
  });
}

// نتيجة الوحدة في التقرير: عمود «السيستم» + عمود «زيادة / عجز»
class UnitDayResult {
  final double? sys; // مجموع السيستم المتاح (null = مفيش ولا صورة سيستم)
  final double? diff; // null = مش محسوب (ناقص صورة / محتاج مراجعة / مفيش شغل)
  final String text; // اللي بيتكتب في عمود «زيادة / عجز»
  const UnitDayResult(this.sys, this.diff, this.text);
}

UnitDayResult unitDayResult(List<MachineDayIn> ms) {
  final used = ms.where((m) => m.hasBatch || m.hasSys).toList()
    ..sort((a, b) => a.orderNum.compareTo(b.orderNum));
  if (used.isEmpty) return const UnitDayResult(null, null, '');
  var sys = 0.0, batch = 0.0;
  var anySys = false;
  final noSys = <String>[], noBatch = <String>[], rv = <String>[];
  for (final m in used) {
    batch += m.batch;
    if (m.hasSys) {
      if (m.sysAmount == null) {
        rv.add(m.label);
      } else {
        sys += m.sysAmount!;
        anySys = true;
      }
    }
    if (m.hasBatch && !m.hasSys) noSys.add(m.label);
    if (m.hasSys && !m.hasBatch) noBatch.add(m.label);
  }
  final sysV = anySys ? round2(sys) : null;
  final notes = <String>[
    if (noSys.isNotEmpty) 'ناقص سيستم: ${noSys.join('، ')}',
    if (noBatch.isNotEmpty) 'ناقص باتش: ${noBatch.join('، ')}',
    if (rv.isNotEmpty) 'السيستم محتاج مراجعة: ${rv.join('، ')}',
  ];
  if (notes.isNotEmpty) return UnitDayResult(sysV, null, notes.join(' - '));
  final d = round2(batch - sys);
  return UnitDayResult(sysV, d, dayDiffWord(d));
}

// سطر إشعار اكتمال ماكينة (الباتش + السيستم وصلوا). null = لسه ناقص واحد منهم
String? machineDoneLine(MachineDayIn m) {
  if (!m.hasBatch || !m.hasSys) return null;
  if (m.sysAmount == null) return '⚠️ ${m.label}: السيستم محتاج مراجعة';
  final d = round2(m.batch - m.sysAmount!);
  if (d == 0) return '✅ ${m.label} تمام';
  return '⚠️ ${m.label}: ${dayDiffWord(d)}';
}

// مرة واحدة لكل ماكينة في اليوم: بيرجع السطور اللي لازم تتبعت ويحدّث الذاكرة.
// النتيجة لو اتغيرت (صورة اتبعتت تاني/اتصلحت) بتتبعت تاني.
List<String> doneLinesToSend(
  Map<String, dynamic> memo,
  String day,
  Map<int, String> current,
) {
  if (memo['day'] != day) {
    memo
      ..clear()
      ..['day'] = day
      ..['m'] = <String, dynamic>{};
  }
  final m = (memo['m'] is Map)
      ? Map<String, dynamic>.from(memo['m'] as Map)
      : <String, dynamic>{};
  final out = <String>[];
  final keys = current.keys.toList()..sort();
  for (final k in keys) {
    final line = current[k]!;
    if (m['$k'] == line) continue;
    m['$k'] = line;
    out.add(line);
  }
  memo['m'] = m;
  return out;
}

String _xmlEsc(String s) => s
    .replaceAll('&', '&amp;')
    .replaceAll('<', '&lt;')
    .replaceAll('>', '&gt;')
    .replaceAll('"', '&quot;');

String? _cellStyle(String xml, String col, int row) {
  final rm = _findRow(xml, row);
  if (rm == null) return null;
  for (final m in _cellRe.allMatches(rm.group(0)!)) {
    final open = RegExp(r'<c\b[^>]*?>').firstMatch(m.group(0)!)!.group(0)!;
    final r = RegExp(r'\br="([A-Z]+)\d+"').firstMatch(open);
    if (r == null || r.group(1) != col) continue;
    return RegExp(r'\bs="(\d+)"').firstMatch(open)?.group(1);
  }
  return null;
}

List<String> _sharedStrings(Archive arc) {
  for (final f in arc.files) {
    if (f.name != 'xl/sharedStrings.xml') continue;
    final x = utf8.decode(f.content as List<int>, allowMalformed: true);
    return [
      for (final si in RegExp(r'<si\b[^>]*>(.*?)</si>', dotAll: true)
          .allMatches(x))
        RegExp(r'<t\b[^>]*>([^<]*)</t>')
            .allMatches(si.group(1)!)
            .map((t) => _xmlUnesc(t.group(1)!))
            .join(),
    ];
  }
  return const <String>[];
}

String _xmlUnesc(String s) => s
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'")
    .replaceAll('&amp;', '&');

String _cellText(String xml, String col, int row, List<String> sst) {
  final rm = _findRow(xml, row);
  if (rm == null) return '';
  for (final m in _cellRe.allMatches(rm.group(0)!)) {
    final cell = m.group(0)!;
    final open = RegExp(r'<c\b[^>]*?>').firstMatch(cell)!.group(0)!;
    final r = RegExp(r'\br="([A-Z]+)\d+"').firstMatch(open);
    if (r == null || r.group(1) != col) continue;
    final t = RegExp(r'\bt="([^"]+)"').firstMatch(open)?.group(1);
    if (t == 'inlineStr') {
      return RegExp(r'<t\b[^>]*>([^<]*)</t>')
          .allMatches(cell)
          .map((x) => _xmlUnesc(x.group(1)!))
          .join()
          .trim();
    }
    final v = RegExp(r'<v>([^<]*)</v>').firstMatch(cell)?.group(1);
    if (v == null) return '';
    if (t == 's') {
      final i = int.tryParse(v);
      return (i != null && i >= 0 && i < sst.length) ? sst[i].trim() : '';
    }
    return _xmlUnesc(v).trim();
  }
  return '';
}

String _strCell(String ref, String? st, String text) => text.isEmpty
    ? '<c r="$ref"${st != null ? ' s="$st"' : ''}/>'
    : '<c r="$ref"${st != null ? ' s="$st"' : ''} t="inlineStr"><is><t>${_xmlEsc(text)}</t></is></c>';

String _numCell(String ref, String? st, double? v) => v == null
    ? '<c r="$ref"${st != null ? ' s="$st"' : ''}/>'
    : '<c r="$ref"${st != null ? ' s="$st"' : ''}><v>${round2(v)}</v></c>';

// عرض عمود لو مش متعرّف في القالب
String _ensureColWidth(String xml, int col, double width) {
  final cm = RegExp(r'<cols>(.*?)</cols>', dotAll: true).firstMatch(xml);
  if (cm != null) {
    for (final c in RegExp(r'<col\b[^>]*/?>').allMatches(cm.group(1)!)) {
      final mn = int.tryParse(
            RegExp(r'\bmin="(\d+)"').firstMatch(c.group(0)!)?.group(1) ?? '',
          ) ??
          0;
      final mx = int.tryParse(
            RegExp(r'\bmax="(\d+)"').firstMatch(c.group(0)!)?.group(1) ?? '',
          ) ??
          0;
      if (col >= mn && col <= mx) return xml;
    }
    final add = '<col min="$col" max="$col" width="$width" customWidth="1"/>';
    // الأعمدة لازم تكون مترتبة: نحطه قبل أول عمود أكبر منه
    final inner = cm.group(1)!;
    var pos = inner.length;
    for (final c in RegExp(r'<col\b[^>]*/?>').allMatches(inner)) {
      final mn = int.tryParse(
            RegExp(r'\bmin="(\d+)"').firstMatch(c.group(0)!)?.group(1) ?? '',
          ) ??
          0;
      if (mn > col) {
        pos = c.start;
        break;
      }
    }
    final ni = inner.replaceRange(pos, pos, add);
    return xml.replaceRange(cm.start, cm.end, '<cols>$ni</cols>');
  }
  final i = xml.indexOf('<sheetData');
  if (i < 0) return xml;
  return xml.replaceRange(
    i,
    i,
    '<cols><col min="$col" max="$col" width="$width" customWidth="1"/></cols>',
  );
}

double _colWidthOf(String xml, int col, double def) {
  final cm = RegExp(r'<cols>(.*?)</cols>', dotAll: true).firstMatch(xml);
  if (cm == null) return def;
  for (final c in RegExp(r'<col\b[^>]*/?>').allMatches(cm.group(1)!)) {
    final t = c.group(0)!;
    final mn = int.tryParse(RegExp(r'\bmin="(\d+)"').firstMatch(t)?.group(1) ?? '') ?? 0;
    final mx = int.tryParse(RegExp(r'\bmax="(\d+)"').firstMatch(t)?.group(1) ?? '') ?? 0;
    if (col >= mn && col <= mx) {
      return double.tryParse(
            RegExp(r'\bwidth="([\d.]+)"').firstMatch(t)?.group(1) ?? '',
          ) ??
          def;
    }
  }
  return def;
}

// نفس الإكسيل اليومي بالظبط (نفس القالب ونفس C/D/F) + عمودين «السيستم» و«زيادة / عجز» بنفس تنسيق
// آخر عمود في القالب + صفحة تانية «زيادة وعجز». كله بتعديل XML القالب علشان التنسيق ميتغيرش.
List<int> buildDayDiffXlsx(
  List<int> tpl,
  Map<int, double> totals,
  Map<int, int> counts,
  Map<int, UnitDayResult> units,
) {
  final filled = fillTemplate(tpl, totals, counts);
  final arc = ZipDecoder().decodeBytes(filled);
  final sheetPath = _firstSheetPath(arc);
  final sst = _sharedStrings(arc);
  String? textOf(String n) {
    for (final f in arc.files) {
      if (f.name == n) {
        return utf8.decode(f.content as List<int>, allowMalformed: true);
      }
    }
    return null;
  }

  var sheet = textOf(sheetPath);
  if (sheet == null) throw Exception('sheet not found: $sheetPath');
  final hdrSt = _cellStyle(sheet, 'G', 1) ?? _cellStyle(sheet, 'B', 1);
  final plus = <List<Object>>[], minus = <List<Object>>[];
  for (var r = 1; r <= 11; r++) {
    if (r == 1) {
      sheet = _setCell(sheet!, 'H', 1, (ref, st, f) => _strCell(ref, hdrSt, 'السيستم'));
      sheet = _setCell(sheet, 'I', 1, (ref, st, f) => _strCell(ref, hdrSt, 'زيادة / عجز'));
      continue;
    }
    final st = _cellStyle(sheet!, 'G', r) ?? _cellStyle(sheet, 'B', r);
    final u = units[r] ?? const UnitDayResult(null, null, '');
    sheet = _setCell(sheet, 'H', r, (ref, s0, f) => _numCell(ref, st, u.sys));
    sheet = _setCell(sheet, 'I', r, (ref, s0, f) => _strCell(ref, st, u.text));
    if (u.diff != null && u.diff != 0) {
      final name = _cellText(sheet, 'B', r, sst);
      final sup = _cellText(sheet, 'G', r, sst);
      (u.diff! > 0 ? plus : minus).add([name, u.diff!.abs(), sup]);
    }
  }
  final wI = math.max(_colWidthOf(sheet!, 6, 13.6), 24.0);
  sheet = _ensureColWidth(sheet, 8, _colWidthOf(sheet, 7, 14.95));
  sheet = _ensureColWidth(sheet, 9, wI);
  sheet = sheet.replaceFirstMapped(
    RegExp(r'<dimension ref="([A-Z]+\d+):[A-Z]+(\d+)"'),
    (m) => '<dimension ref="${m.group(1)}:I${m.group(2)}"',
  );

  // ── الصفحة التانية ──
  final bodySt = _cellStyle(sheet, 'B', 2);
  final rtl = RegExp(r'<sheetView\b[^>]*rightToLeft="1"').hasMatch(sheet);
  final wUnit = _colWidthOf(sheet, 2, 19.25);
  final rowsN = math.max(plus.length, minus.length);
  final sb = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    ..write(
      '<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
      'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">',
    )
    ..write('<sheetViews><sheetView workbookViewId="0"${rtl ? ' rightToLeft="1"' : ''}/></sheetViews>')
    ..write('<sheetFormatPr defaultRowHeight="15"/>')
    ..write('<cols>'
        '<col min="1" max="1" width="$wUnit" customWidth="1"/>'
        '<col min="2" max="3" width="15" customWidth="1"/>'
        '<col min="4" max="4" width="3" customWidth="1"/>'
        '<col min="5" max="5" width="$wUnit" customWidth="1"/>'
        '<col min="6" max="7" width="15" customWidth="1"/>'
        '</cols>')
    ..write('<sheetData>');
  sb.write('<row r="1">');
  for (final e in const [
    ['A', 'وحدات فيها زيادة'],
    ['B', 'الزيادة'],
    ['C', 'المشرف'],
    ['E', 'وحدات فيها عجز'],
    ['F', 'العجز'],
    ['G', 'المشرف'],
  ]) {
    sb.write(_strCell('${e[0]}1', hdrSt, e[1]));
  }
  sb.write('</row>');
  for (var i = 0; i < rowsN; i++) {
    final r = i + 2;
    sb.write('<row r="$r">');
    if (i < plus.length) {
      sb
        ..write(_strCell('A$r', bodySt, plus[i][0] as String))
        ..write(_numCell('B$r', bodySt, plus[i][1] as double))
        ..write(_strCell('C$r', bodySt, plus[i][2] as String));
    }
    if (i < minus.length) {
      sb
        ..write(_strCell('E$r', bodySt, minus[i][0] as String))
        ..write(_numCell('F$r', bodySt, minus[i][1] as double))
        ..write(_strCell('G$r', bodySt, minus[i][2] as String));
    }
    sb.write('</row>');
  }
  if (rowsN == 0) {
    sb.write('<row r="2">${_strCell('A2', bodySt, 'مفيش زيادة ولا عجز')}</row>');
  }
  sb
    ..write('</sheetData>')
    ..write('<pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>')
    ..write('</worksheet>');

  // اسم ملف ومعرّف مش مستخدمين
  final names = arc.files.map((f) => f.name).toSet();
  var n = 2;
  while (names.contains('xl/worksheets/sheet$n.xml')) {
    n++;
  }
  final newPath = 'xl/worksheets/sheet$n.xml';
  var wb = textOf('xl/workbook.xml')!;
  var rels = textOf('xl/_rels/workbook.xml.rels')!;
  var ct = textOf('[Content_Types].xml')!;
  var rid = 'rIdA2R1';
  var k = 1;
  while (rels.contains('Id="$rid"')) {
    rid = 'rIdA2R${++k}';
  }
  var maxId = 0;
  for (final m in RegExp(r'<sheet\b[^>]*\bsheetId="(\d+)"').allMatches(wb)) {
    maxId = math.max(maxId, int.parse(m.group(1)!));
  }
  // نفس بادئة الـ namespace بتاعة r:id اللي في الملف
  final pfx =
      RegExp(r'<sheet\b[^>]*?\s([A-Za-z0-9]+):id="').firstMatch(wb)?.group(1) ?? 'r';
  wb = wb.replaceFirst(
    '</sheets>',
    '<sheet name="زيادة وعجز" sheetId="${maxId + 1}" $pfx:id="$rid"/></sheets>',
  );
  rels = rels.replaceFirst(
    '</Relationships>',
    '<Relationship Id="$rid" '
        'Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" '
        'Target="worksheets/sheet$n.xml"/></Relationships>',
  );
  if (!ct.contains('PartName="/$newPath"')) {
    ct = ct.replaceFirst(
      '</Types>',
      '<Override PartName="/$newPath" '
          'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>',
    );
  }

  final out = Archive();
  void put(String name, String s) {
    final b = utf8.encode(s);
    out.addFile(ArchiveFile(name, b.length, b));
  }

  for (final f in arc.files) {
    if (!f.isFile) continue;
    if (f.name == sheetPath) {
      put(f.name, sheet);
    } else if (f.name == 'xl/workbook.xml') {
      put(f.name, wb);
    } else if (f.name == 'xl/_rels/workbook.xml.rels') {
      put(f.name, rels);
    } else if (f.name == '[Content_Types].xml') {
      put(f.name, ct);
    } else {
      final c = f.content as List<int>;
      out.addFile(ArchiveFile(f.name, c.length, c));
    }
  }
  put(newPath, sb.toString());
  final enc = ZipEncoder().encode(out);
  if (enc == null) throw Exception('zip encode failed');
  return enc;
}

// ───────────────── v110b: تقرير آخر اليوم على «شيت الماكينات» (كل ماكينة في صفها) ─────────────────
// القالب بتاع أحمد نفسه (مش متكتب في الكود): «تقرير الماكينات.xlsx» في فولدر A2R@POS.
// بيتملا عمود visa بمبلغ باتشات كل ماكينة، والكاش بيفضل زي ما هو، ويتضاف عمودين «السيستم» و«زيادة / عجز»
// كأعمدة في نفس الجدول (Table) علشان التنسيق يفضل واحد، + صفحة «زيادة وعجز».
const String kMachineSheetName = 'تقرير الماكينات.xlsx';

String _arNormV110b(String s) {
  var t = s.replaceAll('\u0640', '');
  t = t
      .replaceAll(RegExp('[أإآ]'), 'ا')
      .replaceAll('ة', 'ه')
      .replaceAll('ى', 'ي');
  const ad = '٠١٢٣٤٥٦٧٨٩';
  for (var i = 0; i < 10; i++) {
    t = t.replaceAll(ad[i], '$i');
  }
  return t;
}

// اسم الماكينة/الوحدة → مفتاح للمقارنة + رقم الماكينة (لو مكتوب في الآخر)
({String key, int? num}) machineNameKey(String s) {
  var t = _arNormV110b(s).trim();
  int? n;
  final m = RegExp(r'(\d+)\s*$').firstMatch(t);
  if (m != null) {
    n = int.parse(m.group(1)!);
    t = t.substring(0, m.start);
  }
  t = t.replaceAll(RegExp(r'[\s\.\-_/،,]+'), '');
  var changed = true;
  while (changed) {
    changed = false;
    for (final p in const ['وحدهمرور', 'وحده', 'مرور', 'منفذ', 'مجمع', 'قم']) {
      if (t.startsWith(p) && t.length > p.length + 2) {
        t = t.substring(p.length);
        changed = true;
      }
    }
  }
  return (key: t, num: n);
}

// ماكينة من جدول الماكينات في التطبيق + بيانات يومها
class MachineRef {
  final String unitName;
  final int? k; // ترتيبها وسط الماكينات الأساسية في الوحدة (null = احتياطي)
  final int mainCount; // عدد الماكينات الأساسية في الوحدة
  final String label;
  final MachineDayIn? day;
  const MachineRef({
    required this.unitName,
    required this.k,
    required this.mainCount,
    required this.label,
    this.day,
  });
}

// زيادة/عجز لماكينة واحدة. '' = مفيش باتش ولا سيستم
String machineDiffText(MachineDayIn? m) {
  if (m == null || (!m.hasBatch && !m.hasSys)) return '';
  if (m.hasBatch && !m.hasSys) return 'ناقص سيستم';
  if (!m.hasBatch && m.hasSys) return 'ناقص باتش';
  if (m.sysAmount == null) return 'السيستم محتاج مراجعة';
  return dayDiffWord(m.batch - m.sysAmount!);
}

double? machineDiff(MachineDayIn? m) {
  if (m == null || !m.hasBatch || !m.hasSys || m.sysAmount == null) return null;
  return round2(m.batch - m.sysAmount!);
}

// صف الشيت → الماكينة. null = مش لاقيها
MachineRef? matchSheetRow(String rowName, List<MachineRef> refs) {
  final r = machineNameKey(rowName);
  if (r.key.isEmpty) return null;
  bool same(MachineRef m) {
    final k = machineNameKey(m.unitName).key;
    return k == r.key || (k.length >= 3 && r.key.contains(k)) || (r.key.length >= 3 && k.contains(r.key));
  }

  final cands = refs.where((m) => m.k != null && same(m)).toList();
  if (cands.isEmpty) return null;
  // لو أكتر من وحدة اتطابقت بالاحتواء، الأقرب في الطول
  final exact = cands.where((m) => machineNameKey(m.unitName).key == r.key).toList();
  final pool = exact.isNotEmpty ? exact : cands;
  if (r.num == null) {
    final one = pool.where((m) => m.mainCount == 1).toList();
    return one.length == 1 ? one.first : null;
  }
  final hit = pool.where((m) => m.k == r.num).toList();
  return hit.length == 1 ? hit.first : null;
}

class MachineSheetResult {
  final List<int> bytes;
  final List<String> unmatchedRows; // صفوف في الشيت ملهاش ماكينة
  final List<MachineRef> notInSheet; // ماكينات اشتغلت النهارده ومش في الشيت (احتياطي مثلاً)
  final List<String> mapping; // «صف 4: وحدة مرور ابيس 1 ← أبيس 1»
  final int plus, minus, missing;
  const MachineSheetResult(
    this.bytes,
    this.unmatchedRows,
    this.notInSheet,
    this.mapping,
    this.plus,
    this.minus,
    this.missing,
  );
}

String _colNameV110b(int n) {
  var s = '';
  while (n > 0) {
    final r = (n - 1) % 26;
    s = String.fromCharCode(65 + r) + s;
    n = (n - 1) ~/ 26;
  }
  return s;
}

// بيضيف نص لـ sharedStrings وبيرجع رقمه (عناوين الجدول لازم تبقى نص عادي)
int _sstAdd(List<String> sstXml, String text) {
  var x = sstXml[0];
  final items = RegExp(r'<si\b').allMatches(x).length;
  x = x.replaceFirst('</sst>', '<si><t xml:space="preserve">${_xmlEsc(text)}</t></si></sst>');
  x = x.replaceFirstMapped(RegExp(r'uniqueCount="\d+"'), (_) => 'uniqueCount="${items + 1}"');
  x = x.replaceFirstMapped(RegExp(r'\bcount="(\d+)"'), (m) => 'count="${int.parse(m.group(1)!) + 1}"');
  sstXml[0] = x;
  return items;
}

String _headerCell(String ref, String? st, int sstIdx) =>
    '<c r="$ref"${st != null ? ' s="$st"' : ''} t="s"><v>$sstIdx</v></c>';

// قيم الخلايا الرقمية (للحساب)
Map<String, double> _numValues(String sheet) {
  final out = <String, double>{};
  for (final m in _cellRe.allMatches(sheet)) {
    final cell = m.group(0)!;
    final open = RegExp(r'<c\b[^>]*?>').firstMatch(cell)?.group(0) ?? cell;
    final r = RegExp(r'\br="([A-Z]+\d+)"').firstMatch(open)?.group(1);
    if (r == null) continue;
    final t = RegExp(r'\bt="([^"]+)"').firstMatch(open)?.group(1);
    if (t != null && t != 'n') continue;
    final v = RegExp(r'<v>([^<]*)</v>').firstMatch(cell)?.group(1);
    final d = double.tryParse(v ?? '');
    if (d != null) out[r] = d;
  }
  return out;
}

// بيحسب القيم المحفوظة للمعادلات البسيطة (جمع خلايا / SUM / SUBTOTAL 109 / visa+cash في الجدول)
// علشان الملف يبان صح حتى في برامج الموبايل اللي مبتعيدش الحساب. المعادلات نفسها مبتتغيرش.
String _recalcSimple(String sheet, {required int visaCol, required int cashCol}) {
  for (var pass = 0; pass < 3; pass++) {
    final vals = _numValues(sheet);
    double cv(String ref) => vals[ref] ?? 0.0;
    final edits = <(int, int, String)>[];
    for (final m in _cellRe.allMatches(sheet)) {
      final cell = m.group(0)!;
      final fm = RegExp(r'<f>([^<]*)</f>').firstMatch(cell);
      if (fm == null) continue;
      final open = RegExp(r'<c\b[^>]*?>').firstMatch(cell)!.group(0)!;
      final ref = RegExp(r'\br="([A-Z]+)(\d+)"').firstMatch(open);
      if (ref == null) continue;
      final row = int.parse(ref.group(2)!);
      final f = _xmlUnesc(fm.group(1)!).replaceAll(' ', '');
      double? val;
      final sumCells = RegExp(r'^\(?([A-Z]+\d+(?:\+[A-Z]+\d+)*)\)?$').firstMatch(f);
      final rng = RegExp(r'^(?:SUBTOTAL\(109,|SUM\()([A-Z]+)(\d+):([A-Z]+)(\d+)\)$').firstMatch(f);
      if (sumCells != null) {
        val = sumCells.group(1)!.split('+').fold<double>(0.0, (a, r) => a + cv(r));
      } else if (rng != null) {
        final c1 = _colNum(rng.group(1)!), c2 = _colNum(rng.group(3)!);
        final r1 = int.parse(rng.group(2)!), r2 = int.parse(rng.group(4)!);
        var s = 0.0;
        for (var c = c1; c <= c2; c++) {
          for (var r = r1; r <= r2; r++) {
            s += cv('${_colNameV110b(c)}$r');
          }
        }
        val = s;
      } else if (f.contains('[visa]') && f.contains('[cash]') && f.contains('+')) {
        val = cv('${_colNameV110b(visaCol)}$row') + cv('${_colNameV110b(cashCol)}$row');
      }
      if (val == null) continue;
      final st = RegExp(r'\bs="(\d+)"').firstMatch(open)?.group(1);
      final nc =
          '<c r="${ref.group(1)}$row"${st != null ? ' s="$st"' : ''}>${fm.group(0)}<v>${round2(val)}</v></c>';
      if (nc != cell) edits.add((m.start, m.end, nc));
    }
    if (edits.isEmpty) break;
    for (final e in edits.reversed) {
      sheet = sheet.replaceRange(e.$1, e.$2, e.$3);
    }
  }
  return sheet;
}

List<int> _zipOut(Archive arc, Map<String, String> replace, Map<String, String> add, Set<String> drop) {
  final out = Archive();
  for (final f in arc.files) {
    if (!f.isFile || drop.contains(f.name)) continue;
    final r = replace[f.name];
    if (r != null) {
      final b = utf8.encode(r);
      out.addFile(ArchiveFile(f.name, b.length, b));
    } else {
      final c = f.content as List<int>;
      out.addFile(ArchiveFile(f.name, c.length, c));
    }
  }
  for (final e in add.entries) {
    final b = utf8.encode(e.value);
    out.addFile(ArchiveFile(e.key, b.length, b));
  }
  final enc = ZipEncoder().encode(out);
  if (enc == null) throw Exception('zip encode failed');
  return enc;
}

String _tableXml(int id, String name, String ref, List<String> cols) {
  final sb = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    ..write('<table xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'id="$id" name="$name" displayName="$name" ref="$ref" totalsRowShown="0">')
    ..write('<autoFilter ref="$ref"/>')
    ..write('<tableColumns count="${cols.length}">');
  for (var i = 0; i < cols.length; i++) {
    sb.write('<tableColumn id="${i + 1}" name="${_xmlEsc(cols[i])}"/>');
  }
  sb
    ..write('</tableColumns>')
    ..write('<tableStyleInfo name="TableStyleMedium2" showFirstColumn="0" '
        'showLastColumn="0" showRowStripes="1" showColumnStripes="0"/>')
    ..write('</table>');
  return sb.toString();
}

// ───────── v110d: تنسيق موحّد لخلايا المبالغ (رقمين عشريين + نفس الخط) + عرض الأعمدة ─────────
String _xmlSetAttr(String open, String name, String val) {
  final re = RegExp('\\s$name="[^"]*"');
  if (re.hasMatch(open)) return open.replaceFirst(re, ' $name="$val"');
  final end = open.endsWith('/>') ? open.length - 2 : open.length - 1;
  return '${open.substring(0, end)} $name="$val"${open.substring(end)}';
}

// كتالوج الـ xf بتاع styles.xml: بينسخ ستايل خلية ويغيّر الخط/شكل الرقم بس (اللون والخلفية والحدود زي ما هم)
class XfBookV110d {
  String prefix; // v110e: بيتعدّل لما نضيف خط/خلفية جديدة
  final String suffix, cxOpen;
  final List<String> xfs;
  XfBookV110d._(this.prefix, this.cxOpen, this.xfs, this.suffix);

  // ── v110e: إضافة خط/خلفية + نسخ ستايل بخصائص جديدة ──
  List<String> _itemsV110e(String tag) {
    final m = RegExp('<${tag}s\\b[^>]*>(.*?)</${tag}s>', dotAll: true).firstMatch(prefix);
    if (m == null) return const <String>[];
    return [
      for (final x in RegExp('<$tag(?:\\s[^>]*?)?/>|<$tag(?:\\s[^>]*)?>.*?</$tag>', dotAll: true)
          .allMatches(m.group(1)!))
        x.group(0)!,
    ];
  }

  int addItemV110e(String tag, String xml) {
    final m = RegExp('(<${tag}s\\b[^>]*>)(.*?)(</${tag}s>)', dotAll: true).firstMatch(prefix);
    if (m == null) return -1;
    final n = _itemsV110e(tag).length;
    final open = _xmlSetAttr(m.group(1)!, 'count', '${n + 1}');
    prefix = prefix.replaceRange(m.start, m.end, '$open${m.group(2)}$xml${m.group(3)}');
    return n;
  }

  // نفس خط الجسم بلون تاني
  String coloredFontV110e(int fontId, String rgb) {
    final fonts = _itemsV110e('font');
    final c = '<color rgb="$rgb"/>';
    if (fontId < 0 || fontId >= fonts.length || !fonts[fontId].contains('</font>')) {
      return '<font><b/><sz val="14"/>$c<name val="Arial"/></font>';
    }
    var f = fonts[fontId];
    if (RegExp(r'<color\b[^>]*/>').hasMatch(f)) {
      f = f.replaceFirst(RegExp(r'<color\b[^>]*/>'), c);
    } else if (f.contains('<name')) {
      f = f.replaceFirst('<name', '$c<name');
    } else {
      f = f.replaceFirst('</font>', '$c</font>');
    }
    return f;
  }

  int deriveV110e(int s, Map<String, String> attrs) {
    final src = (s >= 0 && s < xfs.length) ? xfs[s] : xfs[0];
    final om = RegExp(r'<xf\b[^>]*?>').firstMatch(src)!;
    var open = om.group(0)!;
    attrs.forEach((k, v) => open = _xmlSetAttr(open, k, v));
    final nx = src.replaceRange(om.start, om.end, open);
    var idx = xfs.indexOf(nx);
    if (idx < 0) {
      xfs.add(nx);
      idx = xfs.length - 1;
    }
    return idx;
  }
  static XfBookV110d? parse(String? styles) {
    if (styles == null) return null;
    final m = RegExp(r'(<cellXfs\b[^>]*>)(.*?)</cellXfs>', dotAll: true).firstMatch(styles);
    if (m == null) return null;
    final xfs = [
      for (final x in RegExp(r'<xf\b[^>]*?/>|<xf\b[^>]*?[^/]>.*?</xf>', dotAll: true).allMatches(m.group(2)!))
        x.group(0)!,
    ];
    if (xfs.isEmpty) return null;
    return XfBookV110d._(styles.substring(0, m.start), m.group(1)!, xfs, styles.substring(m.end));
  }

  int fontOf(int s) {
    if (s < 0 || s >= xfs.length) return 0;
    return int.tryParse(RegExp(r'\bfontId="(\d+)"').firstMatch(xfs[s])?.group(1) ?? '') ?? 0;
  }

  final Map<String, int> _cache = {};
  int restyle(int s, {required int fontId, int? numFmtId}) {
    final key = '$s|$fontId|$numFmtId';
    final c = _cache[key];
    if (c != null) return c;
    final src = (s >= 0 && s < xfs.length) ? xfs[s] : xfs[0];
    final om = RegExp(r'<xf\b[^>]*?>').firstMatch(src)!;
    var open = om.group(0)!;
    open = _xmlSetAttr(open, 'fontId', '$fontId');
    open = _xmlSetAttr(open, 'applyFont', '1');
    if (numFmtId != null) {
      open = _xmlSetAttr(open, 'numFmtId', '$numFmtId');
      open = _xmlSetAttr(open, 'applyNumberFormat', '1');
    }
    final nx = src.replaceRange(om.start, om.end, open);
    var idx = xfs.indexOf(nx);
    if (idx < 0) {
      xfs.add(nx);
      idx = xfs.length - 1;
    }
    _cache[key] = idx;
    return idx;
  }

  String build() {
    final open = _xmlSetAttr(cxOpen, 'count', '${xfs.length}');
    return '$prefix$open${xfs.join()}</cellXfs>$suffix';
  }
}

// بيغيّر s="..." لخلية موجودة (الخلية الفاضية اللي مش موجودة بتفضل زي ما هي)
String _restyleCellV110d(String sheet, String col, int row, int Function(int s) f) {
  final rm = _findRow(sheet, row);
  if (rm == null) return sheet;
  var rowXml = rm.group(0)!;
  for (final m in _cellRe.allMatches(rowXml)) {
    final cell = m.group(0)!;
    final om = RegExp(r'<c\b[^>]*?>').firstMatch(cell)!;
    final r = RegExp(r'\br="([A-Z]+)\d+"').firstMatch(om.group(0)!);
    if (r == null || r.group(1) != col) continue;
    final s0 = int.tryParse(RegExp(r'\bs="(\d+)"').firstMatch(om.group(0)!)?.group(1) ?? '') ?? 0;
    final open = _xmlSetAttr(om.group(0)!, 's', '${f(s0)}');
    rowXml = rowXml.replaceRange(m.start, m.end, cell.replaceRange(om.start, om.end, open));
    return sheet.replaceRange(rm.start, rm.end, rowXml);
  }
  return sheet;
}

// أقل عرض للعمود: لو أصغر بنكبّره (ولو متعرّف ضمن مدى بنفصله)
String _minColWidthV110d(String xml, int col, double width) {
  final cm = RegExp(r'<cols>(.*?)</cols>', dotAll: true).firstMatch(xml);
  if (cm == null) return _ensureColWidth(xml, col, width);
  final inner = cm.group(1)!;
  for (final c in RegExp(r'<col\b[^>]*/?>').allMatches(inner)) {
    final t = c.group(0)!;
    final mn = int.tryParse(RegExp(r'\bmin="(\d+)"').firstMatch(t)?.group(1) ?? '') ?? 0;
    final mx = int.tryParse(RegExp(r'\bmax="(\d+)"').firstMatch(t)?.group(1) ?? '') ?? 0;
    if (col < mn || col > mx) continue;
    final w0 = double.tryParse(RegExp(r'\bwidth="([\d.]+)"').firstMatch(t)?.group(1) ?? '') ?? 0;
    if (w0 >= width) return xml;
    String piece(int a, int b, {double? w}) {
      var p = _xmlSetAttr(_xmlSetAttr(t, 'min', '$a'), 'max', '$b');
      if (w != null) p = _xmlSetAttr(_xmlSetAttr(p, 'width', '$w'), 'customWidth', '1');
      return p;
    }

    final parts = [
      if (mn < col) piece(mn, col - 1),
      piece(col, col, w: width),
      if (mx > col) piece(col + 1, mx),
    ].join();
    final ni = inner.replaceRange(c.start, c.end, parts);
    return xml.replaceRange(cm.start, cm.end, '<cols>$ni</cols>');
  }
  return _ensureColWidth(xml, col, width);
}

// أكتر خط مستخدم في خلايا الجدول العادية (من غير صف العناوين والإجمالي)
int bodyFontV110d(String sheet, XfBookV110d book, int r1, int r2, int c1, int c2) {
  final cnt = <int, int>{};
  for (var r = r1; r <= r2; r++) {
    for (var c = c1; c <= c2; c++) {
      final s = _cellStyle(sheet, _colNameV110b(c), r);
      if (s == null) continue;
      final f = book.fontOf(int.parse(s));
      cnt[f] = (cnt[f] ?? 0) + 1;
    }
  }
  if (cnt.isEmpty) return book.fontOf(0);
  return cnt.entries.reduce((a, b) => b.value > a.value ? b : a).key;
}

// v110e: معادلة خلية (من غير =)، null = مفيش معادلة
String? cellFormulaV110e(String xml, String col, int row) {
  final rm = _findRow(xml, row);
  if (rm == null) return null;
  for (final m in _cellRe.allMatches(rm.group(0)!)) {
    final cell = m.group(0)!;
    final open = RegExp(r'<c\b[^>]*?>').firstMatch(cell)!.group(0)!;
    final r = RegExp(r'\br="([A-Z]+)\d+"').firstMatch(open);
    if (r == null || r.group(1) != col) continue;
    final f = RegExp(r'<f\b[^>]*>([^<]*)</f>').firstMatch(cell)?.group(1);
    return f == null ? null : _xmlUnesc(f);
  }
  return null;
}

// v110e: وحدة في صفحة «زيادة وعجز»
class UnitNetV110e {
  final String label;
  final double? net; // null = ناقص صور
  final String note;
  const UnitNetV110e(this.label, this.net, this.note);
}

// الوحدات = معادلات عمود «الاجمالي» (كل معادلة بتجمع صفوف ماكيناتها) + اسم الوحدة في العمود اللي بعده.
// الصفوف اللي مش في أي معادلة بتتجمع باسمها من غير رقم الماكينة.
List<({String label, List<int> rows})> unitGroupsV110e(
  String sheet,
  List<String> sst,
  Map<int, String> rowNames,
  int? grandCol,
  int lastCol,
) {
  final groups = <({String label, List<int> rows})>[];
  final covered = <int>{};
  if (grandCol != null && grandCol + 1 <= lastCol) {
    final gL = _colNameV110b(grandCol), lL = _colNameV110b(grandCol + 1);
    final rowsSorted = rowNames.keys.toList()..sort();
    for (final r in rowsSorted) {
      final f = cellFormulaV110e(sheet, gL, r);
      if (f == null) continue;
      final label = _cellText(sheet, lL, r, sst).trim();
      if (label.isEmpty) continue;
      final rows = <int>{};
      for (final m in RegExp(r'\$?[A-Z]{1,3}\$?(\d+)(?::\$?[A-Z]{1,3}\$?(\d+))?').allMatches(f)) {
        final a = int.parse(m.group(1)!);
        final b = m.group(2) != null ? int.parse(m.group(2)!) : a;
        for (var x = math.min(a, b); x <= math.max(a, b); x++) {
          if (rowNames.containsKey(x) && !covered.contains(x)) rows.add(x);
        }
      }
      if (rows.isEmpty) continue;
      covered.addAll(rows);
      groups.add((label: label, rows: rows.toList()..sort()));
    }
  }
  String keyOf(int r) => machineNameKey(rowNames[r]!).key;
  for (final r in rowNames.keys.toList()..sort()) {
    if (covered.contains(r)) continue;
    final k = keyOf(r);
    final hit = groups.where((g) => g.rows.any((x) => keyOf(x) == k)).toList();
    if (hit.isNotEmpty) {
      hit.first.rows
        ..add(r)
        ..sort();
      continue;
    }
    final nm = rowNames[r]!;
    var lbl = nm.replaceAll(RegExp(r'[\s0-9٠-٩]+$'), '');
    lbl = lbl.replaceFirst(RegExp(r'^\s*وحد[ةه]\s+مرور\s+'), '').trim();
    groups.add((label: lbl.isEmpty ? nm.trim() : lbl, rows: [r]));
  }
  groups.sort((a, b) => a.rows.first.compareTo(b.rows.first));
  return groups;
}

// صافي الوحدة = مجموع باتشات ماكيناتها − مجموع السيستم (الاحتياطي اللي من نفس الوحدة بيتحسب معاها)
UnitNetV110e unitNetV110e(String label, List<MachineRef> ms) {
  final worked = ms.where((m) => m.day != null && (m.day!.hasBatch || m.day!.hasSys)).toList();
  if (worked.isEmpty) return UnitNetV110e(label, 0, 'مشتغلتش');
  final notes = <String>[];
  var b = 0.0, s = 0.0;
  for (final m in worked) {
    final d = m.day!;
    if (d.hasBatch && !d.hasSys) {
      notes.add('ناقص سيستم: ${m.label}');
    } else if (!d.hasBatch && d.hasSys) {
      notes.add('ناقص باتش: ${m.label}');
    } else if (d.sysAmount == null) {
      notes.add('السيستم محتاج مراجعة: ${m.label}');
    } else {
      b += d.batch;
      s += d.sysAmount!;
    }
  }
  if (notes.isNotEmpty) return UnitNetV110e(label, null, notes.join(' - '));
  return UnitNetV110e(label, round2(b - s), '');
}

MachineSheetResult buildMachineSheetXlsx(List<int> tpl, List<MachineRef> refs) {
  final arc = ZipDecoder().decodeBytes(tpl);
  final sheetPath = _firstSheetPath(arc);
  String? textOf(String n) {
    for (final f in arc.files) {
      if (f.name == n) return utf8.decode(f.content as List<int>, allowMalformed: true);
    }
    return null;
  }

  var sheet = textOf(sheetPath);
  if (sheet == null) throw Exception('sheet not found: $sheetPath');
  final sstList = _sharedStrings(arc);
  final sstXml = <String>[
    textOf('xl/sharedStrings.xml') ??
        '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="0" uniqueCount="0"></sst>',
  ];
  final hadSst = textOf('xl/sharedStrings.xml') != null;

  // ── الجدول (Table) بتاع الصفحة الأولى لو موجود ──
  final sheetFile = sheetPath.split('/').last;
  final relsPath = 'xl/worksheets/_rels/$sheetFile.rels';
  final sheetRels = textOf(relsPath);
  String? tablePath, tableXml;
  if (sheetRels != null) {
    final tm = RegExp(r'Target="([^"]*tables/[^"]+)"').firstMatch(sheetRels);
    if (tm != null) {
      tablePath = 'xl/tables/${tm.group(1)!.split('/').last}';
      tableXml = textOf(tablePath);
    }
  }
  int hdrRow, lastRow, firstCol, lastCol;
  if (tableXml != null) {
    final rm = RegExp(r'\bref="([A-Z]+)(\d+):([A-Z]+)(\d+)"').firstMatch(tableXml)!;
    firstCol = _colNum(rm.group(1)!);
    hdrRow = int.parse(rm.group(2)!);
    lastCol = _colNum(rm.group(3)!);
    lastRow = int.parse(rm.group(4)!);
  } else {
    // من غير جدول: صف العناوين = الصف اللي فيه visa
    hdrRow = -1;
    firstCol = 1;
    lastCol = 1;
    lastRow = 0;
    for (var r = 1; r <= 60 && hdrRow < 0; r++) {
      for (var c = 1; c <= 20; c++) {
        if (_cellText(sheet, _colNameV110b(c), r, sstList).toLowerCase().trim() == 'visa') {
          hdrRow = r;
          break;
        }
      }
    }
    if (hdrRow < 0) throw Exception('مش لاقي عمود visa في الشيت');
    for (var c = 1; c <= 30; c++) {
      if (_cellText(sheet, _colNameV110b(c), hdrRow, sstList).isNotEmpty) lastCol = c;
    }
    for (var r = hdrRow + 1; r <= hdrRow + 200; r++) {
      if (_cellText(sheet, 'A', r, sstList).isNotEmpty) lastRow = r;
    }
  }
  int? colOf(bool Function(String h) test) {
    for (var c = firstCol; c <= lastCol; c++) {
      if (test(_cellText(sheet!, _colNameV110b(c), hdrRow, sstList).toLowerCase().trim())) return c;
    }
    return null;
  }

  final visaCol = colOf((h) => h == 'visa' || h.contains('visa') || h.contains('فيزا'));
  if (visaCol == null) throw Exception('مش لاقي عمود visa في الشيت');
  final cashCol = colOf((h) => h == 'cash' || h.contains('كاش')) ?? -1;
  final nameCol = firstCol;
  final sysCol = lastCol + 1, diffCol = lastCol + 2;
  final vL = _colNameV110b(visaCol), sL = _colNameV110b(sysCol), dL = _colNameV110b(diffCol);
  final hdrSt = _cellStyle(sheet, _colNameV110b(lastCol), hdrRow);

  // ── الصفوف ──
  final used = <MachineRef>{};
  final rowNames = <int, String>{}; // v110e
  final rowRefs = <int, MachineRef>{}; // v110e
  final unmatched = <String>[], mapping = <String>[];
  final plus = <List<Object>>[], minus = <List<Object>>[];
  var missing = 0;
  int? totalRow;
  var lastData = hdrRow;
  for (var r = hdrRow + 1; r <= lastRow; r++) {
    final name = _cellText(sheet!, _colNameV110b(nameCol), r, sstList);
    if (name.isEmpty) continue;
    final ln = _arNormV110b(name).toLowerCase().replaceAll(' ', '');
    if (ln == 'total' || ln.contains('اجمالي') || ln == 'الاجمالي') {
      totalRow = r;
      continue;
    }
    lastData = r;
    rowNames[r] = name;
    final m = matchSheetRow(name, refs.where((x) => !used.contains(x)).toList());
    final numSt = _cellStyle(sheet, vL, r);
    final txtSt = _cellStyle(sheet, _colNameV110b(lastCol), r) ?? _cellStyle(sheet, 'A', r);
    if (m == null) {
      unmatched.add(name);
      mapping.add('صف $r: $name ← ؟');
      sheet = _setCell(sheet, sL, r, (ref, s0, f) => _numCell(ref, numSt, null));
      sheet = _setCell(sheet, dL, r, (ref, s0, f) => _strCell(ref, txtSt, ''));
      continue;
    }
    used.add(m);
    rowRefs[r] = m;
    mapping.add('صف $r: $name ← ${m.label}');
    final d = m.day;
    sheet = _setCell(
      sheet,
      vL,
      r,
      (ref, st, f) => _numCell(ref, st, (d != null && d.hasBatch) ? d.batch : null),
    );
    final sysV = (d != null && d.hasSys) ? d.sysAmount : null;
    sheet = _setCell(sheet, sL, r, (ref, s0, f) => _numCell(ref, numSt, sysV));
    final txt = machineDiffText(d);
    sheet = _setCell(sheet, dL, r, (ref, s0, f) => _strCell(ref, txtSt, txt));
    final df = machineDiff(d);
    if (df != null && df != 0) (df > 0 ? plus : minus).add([name, df.abs()]);
    if (txt.isNotEmpty && df == null) missing++;
  }
  // ماكينات اشتغلت ومش في الشيت
  final notIn = refs
      .where((m) => !used.contains(m) && m.day != null && (m.day!.hasBatch || m.day!.hasSys))
      .toList();

  // ── العناوين + صف الإجمالي ──
  final iSys = _sstAdd(sstXml, 'السيستم');
  final iDiff = _sstAdd(sstXml, 'زيادة / عجز');
  sheet = _setCell(sheet!, sL, hdrRow, (ref, s0, f) => _headerCell(ref, hdrSt, iSys));
  sheet = _setCell(sheet, dL, hdrRow, (ref, s0, f) => _headerCell(ref, hdrSt, iDiff));
  if (totalRow != null) {
    final tSt = _cellStyle(sheet, vL, totalRow);
    final t2 = _cellStyle(sheet, 'A', totalRow);
    final tr = totalRow;
    sheet = _setCell(
      sheet,
      sL,
      tr,
      (ref, s0, f) => '<c r="$ref"${tSt != null ? ' s="$tSt"' : ''}>'
          '<f>SUBTOTAL(109,$sL${hdrRow + 1}:$sL$lastData)</f><v>0</v></c>',
    );
    sheet = _setCell(sheet, dL, tr, (ref, s0, f) => _strCell(ref, t2, ''));
  }
  sheet = _recalcSimple(sheet, visaCol: visaCol, cashCol: cashCol);
  // spans اختياري، بنشيله علشان الأعمدة الجديدة
  sheet = sheet.replaceAll(RegExp(r'\sspans="[^"]*"'), '');
  sheet = sheet.replaceFirstMapped(
    RegExp(r'<dimension ref="([A-Z]+)(\d+):([A-Z]+)(\d+)"'),
    (m) {
      final c2 = math.max(_colNum(m.group(3)!), diffCol);
      return '<dimension ref="${m.group(1)}${m.group(2)}:${_colNameV110b(c2)}${m.group(4)}"';
    },
  );
  sheet = _ensureColWidth(sheet, sysCol, math.max(_colWidthOf(sheet, visaCol, 14), 13));
  sheet = _ensureColWidth(sheet, diffCol, 24);
  // لو العمود كان متعرّف بعرض صغير، نكبّره لـ 24
  sheet = sheet.replaceAllMapped(RegExp(r'<col\b[^>]*/?>'), (m) {
    final t = m.group(0)!;
    final mn = int.tryParse(RegExp(r'\bmin="(\d+)"').firstMatch(t)?.group(1) ?? '') ?? 0;
    final mx = int.tryParse(RegExp(r'\bmax="(\d+)"').firstMatch(t)?.group(1) ?? '') ?? 0;
    if (mn == diffCol && mx == diffCol) {
      final w0 = double.tryParse(RegExp(r'\bwidth="([\d.]+)"').firstMatch(t)?.group(1) ?? '') ?? 0;
      if (w0 < 24) return t.replaceFirst(RegExp(r'\bwidth="[\d.]+"'), 'width="24"');
    }
    return t;
  });

  final replace = <String, String>{};
  final add = <String, String>{};
  final drop = <String>{};

  // ── v110d: كل خلايا المبالغ بنفس الخط ورقمين عشريين (0.00)، والأعمدة عريضة كفاية (من غير ########) ──
  var shD = sheet;
  final book = XfBookV110d.parse(textOf('xl/styles.xml'));
  final totalCol = colOf((h) => h == 'total' || h == 'الاجمالي' || h == 'الإجمالي');
  final grandCol = colOf((h) => (h.contains('اجمالي') || h.contains('إجمالي')) && h != 'الاجمالي' && h != 'الإجمالي') ??
      colOf((h) => h.contains('اجمالي') || h.contains('إجمالي'));
  final moneyCols = <int>{visaCol, sysCol, ?totalCol, ?grandCol};
  if (book != null) {
    final bodyFont = bodyFontV110d(shD, book, hdrRow + 1, lastData, firstCol, lastCol);
    final endRow = math.max(lastRow, totalRow ?? 0);
    for (var r = hdrRow + 1; r <= endRow; r++) {
      for (final c in moneyCols) {
        shD = _restyleCellV110d(shD, _colNameV110b(c), r, (s0) => book.restyle(s0, fontId: bodyFont, numFmtId: 2));
      }
      shD = _restyleCellV110d(shD, dL, r, (s0) => book.restyle(s0, fontId: bodyFont));
    }
  }
  for (final c in moneyCols) {
    shD = _minColWidthV110d(shD, c, 16);
  }
  shD = _minColWidthV110d(shD, diffCol, 26);
  sheet = shD;

  // ── توسيع الجدول بالعمودين ──
  if (tableXml != null && tablePath != null) {
    var tx = tableXml;
    final newRef = '${_colNameV110b(firstCol)}$hdrRow:$dL$lastRow';
    tx = tableXml.replaceFirstMapped(
      RegExp(r'(<table\b[^>]*?\bref=")([^"]+)(")'),
      (m) => '${m.group(1)}$newRef${m.group(3)}',
    );
    tx = tx.replaceFirstMapped(
      RegExp(r'(<autoFilter\b[^>]*?\bref=")([^"]+)(")'),
      (m) => '${m.group(1)}$newRef${m.group(3)}',
    );
    var maxId = 0;
    for (final m in RegExp(r'<tableColumn\b[^>]*?\bid="(\d+)"').allMatches(tx)) {
      maxId = math.max(maxId, int.parse(m.group(1)!));
    }
    final cnt = RegExp(r'<tableColumn\b').allMatches(tx).length;
    tx = tx.replaceFirstMapped(RegExp(r'<tableColumns count="\d+"'), (_) => '<tableColumns count="${cnt + 2}"');
    tx = tx.replaceFirst(
      '</tableColumns>',
      '<tableColumn id="${maxId + 1}" name="السيستم"/><tableColumn id="${maxId + 2}" name="زيادة / عجز"/></tableColumns>',
    );
    replace[tablePath] = tx;
  }

  // ── workbook: إعادة الحساب عند الفتح + شيل calcChain (Excel بيبنيها تاني) ──
  var wb = textOf('xl/workbook.xml')!;
  var wbRels = textOf('xl/_rels/workbook.xml.rels')!;
  var ct = textOf('[Content_Types].xml')!;
  if (RegExp(r'<calcPr\b').hasMatch(wb)) {
    wb = wb.replaceFirstMapped(RegExp(r'<calcPr\b([^>]*?)(/?)>'), (m) {
      var a = m.group(1)!.replaceAll(RegExp(r'\sfullCalcOnLoad="[^"]*"'), '');
      return '<calcPr$a fullCalcOnLoad="1"${m.group(2)}>';
    });
  }
  if (textOf('xl/calcChain.xml') != null) {
    drop.add('xl/calcChain.xml');
    wbRels = wbRels.replaceAll(RegExp(r'<Relationship\b[^>]*calcChain[^>]*/>'), '');
    ct = ct.replaceAll(RegExp(r'<Override\b[^>]*calcChain[^>]*/>'), '');
  }

  // ── الصفحة التانية «زيادة وعجز»: جداول بنفس شكل جدول الصفحة الأولى ──
  final names = arc.files.map((f) => f.name).toSet();
  var n = 2;
  while (names.contains('xl/worksheets/sheet$n.xml')) {
    n++;
  }
  final newSheet = 'xl/worksheets/sheet$n.xml';
  var tblId = 0;
  for (final f in arc.files) {
    if (f.name.startsWith('xl/tables/')) {
      final t = textOf(f.name) ?? '';
      final m = RegExp(r'<table\b[^>]*?\bid="(\d+)"').firstMatch(t);
      if (m != null) tblId = math.max(tblId, int.parse(m.group(1)!));
    }
  }
  var tn = 1;
  String nextTablePath() {
    while (names.contains('xl/tables/table$tn.xml') || add.containsKey('xl/tables/table$tn.xml')) {
      tn++;
    }
    return 'xl/tables/table$tn.xml';
  }

  final txtSt2 = _cellStyle(sheet, _colNameV110b(nameCol), hdrRow + 1);
  final numSt2 = _cellStyle(sheet, vL, hdrRow) ?? txtSt2;
  final hSt2 = _cellStyle(sheet, _colNameV110b(nameCol), hdrRow);

  // ── v110e: الصفحة التانية بالوحدات (مش بالماكينات): صافي كل وحدة ──
  final groups = unitGroupsV110e(sheet, sstList, rowNames, grandCol, lastCol);
  final uPlus = <UnitNetV110e>[], uMinus = <UnitNetV110e>[], uMiss = <UnitNetV110e>[];
  for (final g in groups) {
    final ms = <MachineRef>[for (final r in g.rows) ?rowRefs[r]];
    final units = ms.map((m) => m.unitName).toSet();
    for (final x in notIn) {
      if (x.k == null && units.contains(x.unitName) && !ms.contains(x)) ms.add(x);
    }
    final u = unitNetV110e(g.label, ms);
    if (u.net == null) {
      uMiss.add(u);
    } else if (u.net! > 0) {
      uPlus.add(u);
    } else if (u.net! < 0) {
      uMinus.add(u);
    }
  }
  // ألوان: الزيادة أخضر، العجز أحمر، الناقص أصفر (نفس خط الجسم ورقمين عشريين)
  String? pT = txtSt2, pN = numSt2, mT = txtSt2, mN = numSt2, yT = txtSt2, totT = hSt2, totN = hSt2;
  if (book != null) {
    final bf = bodyFontV110d(sheet, book, hdrRow + 1, lastData, firstCol, lastCol);
    final tb = int.tryParse(txtSt2 ?? '') ?? 0;
    final nb = int.tryParse(_cellStyle(sheet, vL, hdrRow + 1) ?? '') ?? tb;
    String fill(String rgb) =>
        '<fill><patternFill patternType="solid"><fgColor rgb="$rgb"/><bgColor indexed="64"/></patternFill></fill>';
    final gF = book.addItemV110e('font', book.coloredFontV110e(bf, 'FF006100'));
    final rF = book.addItemV110e('font', book.coloredFontV110e(bf, 'FF9C0006'));
    final yF = book.addItemV110e('font', book.coloredFontV110e(bf, 'FF9C5700'));
    final gFi = book.addItemV110e('fill', fill('FFC6EFCE'));
    final rFi = book.addItemV110e('fill', fill('FFFFC7CE'));
    final yFi = book.addItemV110e('fill', fill('FFFFEB9C'));
    if (gF >= 0 && rF >= 0 && yF >= 0 && gFi >= 0 && rFi >= 0 && yFi >= 0) {
      Map<String, String> a(int f, int fi, bool num) => {
            'fontId': '$f',
            'applyFont': '1',
            'fillId': '$fi',
            'applyFill': '1',
            if (num) 'numFmtId': '2',
            if (num) 'applyNumberFormat': '1',
          };
      pT = '${book.deriveV110e(tb, a(gF, gFi, false))}';
      pN = '${book.deriveV110e(nb, a(gF, gFi, true))}';
      mT = '${book.deriveV110e(tb, a(rF, rFi, false))}';
      mN = '${book.deriveV110e(nb, a(rF, rFi, true))}';
      yT = '${book.deriveV110e(tb, a(yF, yFi, false))}';
    }
    final hb = int.tryParse(hSt2 ?? '');
    final tFi = book.addItemV110e('fill', fill('FFBDD7EE')); // سطر الإجمالي أزرق فاتح
    if (hb != null && tFi >= 0) {
      totT = '${book.deriveV110e(hb, {'fillId': '$tFi', 'applyFill': '1'})}';
      totN = '${book.deriveV110e(hb, {'fillId': '$tFi', 'applyFill': '1', 'numFmtId': '2', 'applyNumberFormat': '1'})}';
    }
  }
  final missCol = 'G';
  final extraCol = uMiss.isNotEmpty ? 'J' : 'G';
  final blocks = <({
    String col,
    String name,
    List<String> heads,
    List<List<Object?>> rows,
    String? tSt,
    String? nSt,
    bool total,
  })>[
    (
      col: 'A',
      name: 'A2R_Ziada',
      heads: ['وحدات فيها زيادة', 'الزيادة'],
      rows: uPlus.isEmpty ? [['مفيش', null]] : [for (final u in uPlus) [u.label, u.net!]],
      tSt: uPlus.isEmpty ? txtSt2 : pT,
      nSt: uPlus.isEmpty ? numSt2 : pN,
      total: uPlus.isNotEmpty,
    ),
    (
      col: 'D',
      name: 'A2R_Agz',
      heads: ['وحدات فيها عجز', 'العجز'],
      rows: uMinus.isEmpty ? [['مفيش', null]] : [for (final u in uMinus) [u.label, -u.net!]],
      tSt: uMinus.isEmpty ? txtSt2 : mT,
      nSt: uMinus.isEmpty ? numSt2 : mN,
      total: uMinus.isNotEmpty,
    ),
    if (uMiss.isNotEmpty)
      (
        col: missCol,
        name: 'A2R_Naqes',
        heads: ['وحدات ناقصها صور', 'الناقص'],
        rows: [for (final u in uMiss) [u.label, u.note]],
        tSt: yT,
        nSt: yT,
        total: false,
      ),
    if (notIn.isNotEmpty)
      (
        col: extraCol,
        name: 'A2R_Extra',
        heads: ['ماكينة مش في الشيت', 'الباتش', 'السيستم', 'زيادة / عجز'],
        rows: [
          for (final m in notIn)
            [
              m.label,
              m.day!.hasBatch ? m.day!.batch : null,
              m.day!.hasSys ? m.day!.sysAmount : null,
              machineDiffText(m.day),
            ],
        ],
        tSt: txtSt2,
        nSt: numSt2,
        total: false,
      ),
  ];
  final cells = <int, StringBuffer>{};
  final tableRels = <String>[];
  final tableParts = <String>[];
  var rk = 1;
  for (final b in blocks) {
    final c0 = _colNum(b.col);
    final r1 = 1;
    for (var i = 0; i < b.heads.length; i++) {
      final idx = _sstAdd(sstXml, b.heads[i]);
      (cells[r1] ??= StringBuffer()).write(_headerCell('${_colNameV110b(c0 + i)}$r1', hSt2, idx));
    }
    for (var j = 0; j < b.rows.length; j++) {
      final r = r1 + 1 + j;
      for (var i = 0; i < b.heads.length; i++) {
        final v = b.rows[j][i];
        final ref = '${_colNameV110b(c0 + i)}$r';
        (cells[r] ??= StringBuffer()).write(
          v is num ? _numCell(ref, b.nSt, v.toDouble()) : (v == null ? _numCell(ref, b.nSt, null) : _strCell(ref, b.tSt, '$v')),
        );
      }
    }
    if (b.total) {
      // سطر «الإجمالي» تحت الجدول (برّه الجدول علشان الفلتر/الترتيب ميحركوش)
      final rt = r1 + b.rows.length + 1;
      final aC = _colNameV110b(c0 + 1);
      final sum = b.rows.fold<double>(0.0, (a, x) => a + ((x[1] is num) ? (x[1] as num).toDouble() : 0.0));
      (cells[rt] ??= StringBuffer())
        ..write(_strCell('${b.col}$rt', totT, 'الإجمالي'))
        ..write('<c r="$aC$rt"${totN != null ? ' s="$totN"' : ''}><f>SUM($aC${r1 + 1}:$aC${r1 + b.rows.length})</f>'
            '<v>${round2(sum)}</v></c>');
    }
    final ref = '${b.col}$r1:${_colNameV110b(c0 + b.heads.length - 1)}${r1 + b.rows.length}';
    final tp = nextTablePath();
    tblId++;
    add[tp] = _tableXml(tblId, b.name, ref, b.heads);
    final rid = 'rIdT$rk';
    rk++;
    tableRels.add(
      '<Relationship Id="$rid" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/table" '
      'Target="../tables/${tp.split('/').last}"/>',
    );
    tableParts.add('<tablePart r:id="$rid"/>');
    ct = ct.replaceFirst(
      '</Types>',
      '<Override PartName="/$tp" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.table+xml"/></Types>',
    );
  }
  final rtl = RegExp(r'<sheetView\b[^>]*rightToLeft="1"').hasMatch(sheet);
  final wName = _colWidthOf(sheet, nameCol, 26);
  // عرض عمود اسم الوحدة على قد أطول اسم (علشان عمود المبلغ يبان جنبه على الموبايل)
  var maxLen = 'وحدات فيها زيادة'.length;
  for (final u in [...uPlus, ...uMinus, ...uMiss]) {
    maxLen = math.max(maxLen, u.label.length);
  }
  final wUnit = math.min(28.0, math.max(16.0, (maxLen * 1.15 + 3).roundToDouble()));
  final sb = StringBuffer()
    ..write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>')
    ..write('<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" '
        'xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">')
    ..write('<sheetViews><sheetView workbookViewId="0"${rtl ? ' rightToLeft="1"' : ''}/></sheetViews>')
    ..write('<sheetFormatPr defaultRowHeight="18"/>')
    ..write(_cols2V110e(wUnit, wName, uMiss.isNotEmpty))
    ..write('<sheetData>');
  final rowsSorted = cells.keys.toList()..sort();
  for (final r in rowsSorted) {
    sb.write('<row r="$r">${cells[r]}</row>');
  }
  sb
    ..write('</sheetData>')
    ..write('<pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>')
    ..write('<tableParts count="${tableParts.length}">${tableParts.join()}</tableParts>')
    ..write('</worksheet>');
  add[newSheet] = sb.toString();
  add['xl/worksheets/_rels/sheet$n.xml.rels'] =
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
      '${tableRels.join()}</Relationships>';

  var rid = 'rIdA2R1';
  var k = 1;
  while (wbRels.contains('Id="$rid"')) {
    rid = 'rIdA2R${++k}';
  }
  var maxSheetId = 0;
  for (final m in RegExp(r'<sheet\b[^>]*\bsheetId="(\d+)"').allMatches(wb)) {
    maxSheetId = math.max(maxSheetId, int.parse(m.group(1)!));
  }
  final pfx = RegExp(r'<sheet\b[^>]*?\s([A-Za-z0-9]+):id="').firstMatch(wb)?.group(1) ?? 'r';
  wb = wb.replaceFirst(
    '</sheets>',
    '<sheet name="زيادة وعجز" sheetId="${maxSheetId + 1}" $pfx:id="$rid"/></sheets>',
  );
  wbRels = wbRels.replaceFirst(
    '</Relationships>',
    '<Relationship Id="$rid" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" '
        'Target="worksheets/sheet$n.xml"/></Relationships>',
  );
  ct = ct.replaceFirst(
    '</Types>',
    '<Override PartName="/$newSheet" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/></Types>',
  );
  if (!hadSst) {
    add['xl/sharedStrings.xml'] = sstXml[0];
    wbRels = wbRels.replaceFirst(
      '</Relationships>',
      '<Relationship Id="rIdA2RS" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" '
          'Target="sharedStrings.xml"/></Relationships>',
    );
    ct = ct.replaceFirst(
      '</Types>',
      '<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/></Types>',
    );
  } else {
    replace['xl/sharedStrings.xml'] = sstXml[0];
  }
  if (book != null) replace['xl/styles.xml'] = book.build();
  replace[sheetPath] = sheet;
  replace['xl/workbook.xml'] = wb;
  replace['xl/_rels/workbook.xml.rels'] = wbRels;
  replace['[Content_Types].xml'] = ct;
  final bytes = _zipOut(arc, replace, add, drop);
  return MachineSheetResult(bytes, unmatched, notIn, mapping, uPlus.length, uMinus.length, missing);
}

// أعمدة الصفحة التانية: زيادة A–B، فاصل C، عجز D–E، فاصل F، ناقص G–H، ثم الاحتياطي
String _cols2V110e(double wUnit, double wName, bool hasMiss) {
  String c(int a, int b, double w) => '<col min="$a" max="$b" width="$w" customWidth="1"/>';
  final sb = StringBuffer('<cols>')
    ..write(c(1, 1, wUnit))
    ..write(c(2, 2, 16))
    ..write(c(3, 3, 3))
    ..write(c(4, 4, wUnit))
    ..write(c(5, 5, 16))
    ..write(c(6, 6, 3));
  var x = 7;
  if (hasMiss) {
    sb
      ..write(c(7, 7, wUnit))
      ..write(c(8, 8, 36))
      ..write(c(9, 9, 3));
    x = 10;
  }
  sb
    ..write(c(x, x, wName))
    ..write(c(x + 1, x + 2, 16))
    ..write(c(x + 3, x + 3, 26))
    ..write('</cols>');
  return sb.toString();
}

// ───────────────── قنوات النظام (واتساب مباشر / فتح فولدر) ─────────────────
const MethodChannel _chan = MethodChannel('pos/native');

// ───────── سجل الفحص التلقائي + فتح الإيصال من الإشعار ─────────
final ValueNotifier<String?> openReqG = ValueNotifier<String?>(null);
String _lastOpenP = '';
DateTime _lastOpenAt = DateTime(2000);

// طلب فتح إيصال معين (من الإشعار أو من السجل): "home|مفتاح" أو "mach|مفتاح"
void requestOpenG(String payload) {
  final now = DateTime.now();
  if (payload == _lastOpenP && now.difference(_lastOpenAt).inSeconds < 3)
    return; // منع التكرار
  _lastOpenP = payload;
  _lastOpenAt = now;
  openReqG.value = '$payload#${now.microsecondsSinceEpoch}';
}

String? openKeyOf(String? v, String prefix) {
  if (v == null || !v.startsWith(prefix)) return null;
  final h = v.lastIndexOf('#');
  return v.substring(prefix.length, h > prefix.length ? h : v.length);
}

class AutoLogEntry {
  final DateTime t;
  final String tab; // home | mach
  final String title;
  final String text;
  final bool bad;
  final String? payload;
  final String kind; // auto = فحص تلقائي | manual = فحص يدوي | chain = فحص شامل
  // v101: الكروت اللي عملت التنبيه ده (مفاتيح الإيصالات / sys:اسم الصورة) + رقم إشعار التليفون.
  // لما كل الكروت دي تتوافق عليها (✓) التنبيه بيتشال من الجرس والعداد وإشعار التليفون بيتمسح.
  final List<String> keys;
  final int? nid;
  bool resolved;
  AutoLogEntry(
    this.t,
    this.tab,
    this.title,
    this.text,
    this.bad,
    this.payload, {
    this.kind = 'auto',
    this.keys = const <String>[],
    this.nid,
    this.resolved = false,
  });
  Map<String, dynamic> toJson() => {
    't': t.millisecondsSinceEpoch,
    'tab': tab,
    'title': title,
    'text': text,
    'bad': bad,
    'p': payload,
    'k': kind,
    if (keys.isNotEmpty) 'ks': keys,
    if (nid != null) 'nid': nid,
    if (resolved) 'res': true,
  };
  static AutoLogEntry fromJson(Map<String, dynamic> j) => AutoLogEntry(
    DateTime.fromMillisecondsSinceEpoch((j['t'] as num).toInt()),
    (j['tab'] ?? 'home') as String,
    (j['title'] ?? '') as String,
    (j['text'] ?? '') as String,
    j['bad'] == true,
    j['p'] as String?,
    kind: (j['k'] ?? 'auto') as String,
    keys: j['ks'] is List
        ? [for (final k in j['ks'] as List) k.toString()]
        : const <String>[],
    nid: (j['nid'] as num?)?.toInt(),
    resolved: j['res'] == true,
  );
}

final List<AutoLogEntry> autoLogG = <AutoLogEntry>[];
bool _autoLogLoaded = false;
String get _autoLogPath => '$baseDir/auto_log.json';

void loadAutoLog() {
  if (_autoLogLoaded) return;
  _autoLogLoaded = true;
  try {
    final l = readJsonSafe(_autoLogPath);
    if (l is List) {
      for (final e in l) {
        if (e is Map)
          autoLogG.add(AutoLogEntry.fromJson(Map<String, dynamic>.from(e)));
      }
    }
  } catch (_) {}
}

void _saveAutoLog() {
  try {
    writeJsonSafe(_autoLogPath, autoLogG.map((e) => e.toJson()).toList());
  } catch (_) {}
}

final ValueNotifier<int> autoLogTick = ValueNotifier<int>(0);

void _addLog(
  String tab,
  String title,
  String text,
  bool bad,
  String? payload,
  String kind, {
  List<String> keys = const <String>[],
  int? nid,
}) {
  loadAutoLog();
  autoLogG.insert(
    0,
    AutoLogEntry(
      DateTime.now(),
      tab,
      title,
      text,
      bad,
      payload,
      kind: kind,
      keys: keys,
      nid: nid,
    ),
  );
  while (autoLogG.length > 3000) {
    autoLogG.removeLast();
  }
  _saveAutoLog();
  autoLogTick.value++;
}

// بيسجّل في سجل الفحص من غير إشعار (الفحص اليدوي والشامل: بداية ونتيجة وإيقاف وأخطاء وكل ملف)
void logScan({
  required String tab,
  required String title,
  String text = '',
  bool bad = false,
  String kind = 'manual',
  String? openKey,
}) {
  try {
    _addLog(
      tab,
      title,
      text,
      bad,
      openKey == null ? null : '$tab|$openKey',
      kind,
      keys: (bad && openKey != null) ? [openKey] : const <String>[],
    );
  } catch (_) {}
}

final ValueNotifier<int> unreadNotifG = ValueNotifier<int>(0);

// v101: عداد الجرس = الإشعارات التلقائية اللي جت بعد آخر مرة فتحت السجل، من غير اللي اتوافق على كروتها
final Set<AutoLogEntry> _bellUnread = <AutoLogEntry>{};
void _bellMarkSeen() {
  _bellUnread.clear();
  unreadNotifG.value = 0;
}

// للاختبارات بس
void debugBellUnread(AutoLogEntry e) => _bellUnread.add(e);

void _bellRecount() {
  unreadNotifG.value = _bellUnread.where((e) => !e.resolved).length;
}

// v101: بيراجع التنبيهات اللي ليها كروت: لو كل كروت التنبيه اتوافق عليها (✓) بيتشال من الجرس والعداد
// وإشعار التليفون بيتمسح. لو الموافقة اتلغت التنبيه بيرجع في السجل. مبيغيّرش أي نتيجة أو مبلغ.
String _bellSig = '';
void bellReconcile(String tab, bool? Function(String key) okOf) {
  try {
    loadAutoLog();
    var changed = false;
    final sig = StringBuffer();
    for (final e in autoLogG) {
      if (e.tab != tab || !e.bad || e.keys.isEmpty) continue;
      var all = true;
      for (final k in e.keys) {
        if (okOf(k) != true) {
          all = false;
          break;
        }
      }
      sig.write(all ? '1' : '0');
      if (all == e.resolved) continue;
      e.resolved = all;
      changed = true;
      if (all && e.nid != null) {
        _chan
            .invokeMethod('cancelNotify', {'id': e.nid})
            .catchError((_) => null);
      }
    }
    final s2 = '$tab:$sig';
    if (!changed && s2 == _bellSig) return;
    _bellSig = s2;
    if (changed) {
      _saveAutoLog();
      _bellRecount();
      autoLogTick.value++;
    }
  } catch (_) {}
}

class NotificationBellButton extends StatelessWidget {
  const NotificationBellButton({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: unreadNotifG,
      builder: (context, count, _) => IconButton(
        tooltip: tr('سجل الإشعارات'),
        icon: Badge(
          isLabelVisible: count > 0,
          label: w.Text(count > 99 ? '99+' : '$count'),
          child: Icon(
            count > 0
                ? Icons.notifications_active_outlined
                : Icons.notifications_outlined,
          ),
        ),
        onPressed: () {
          _bellMarkSeen();
          showAutoLog(context);
        },
      ),
    );
  }
}

// بيسجّل الإشعار في السجل وبيبعته لشريط التليفون (بصوت واهتزاز لو فيه مشكلة، وهادي لو تمام)
Future<void> postAutoNotify({
  required String tab,
  required String title,
  required String text,
  required bool bad,
  String? openKey,
  List<String> badKeys = const <String>[],
}) async {
  final payload = openKey == null ? null : '$tab|$openKey';
  // v101: رقم ثابت للإشعار علشان يتمسح من شريط التليفون لما الكروت بتاعته تتوافق عليها
  var nid = DateTime.now().millisecondsSinceEpoch % 2000000000;
  if (nid == 7 || nid == 8 || nid == 9) nid = 11;
  _addLog(
    tab,
    title,
    text,
    bad,
    payload,
    'auto',
    keys: bad ? badKeys : const <String>[],
    nid: nid,
  );
  if (autoLogG.isNotEmpty) _bellUnread.add(autoLogG.first);
  _bellRecount();
  try {
    await _chan.invokeMethod('notify', {
      'id': nid,
      'title': tr(title),
      'text': tr(text),
      'alert': bad,
      if (payload != null) 'open': payload,
    });
  } catch (_) {}
}

void showAutoLog(BuildContext context) {
  _bellMarkSeen();
  Navigator.of(context)
      .push(MaterialPageRoute(builder: (_) => const AutoLogPage()));
}

class AutoLogPage extends StatefulWidget {
  const AutoLogPage({super.key});

  @override
  State<AutoLogPage> createState() => _AutoLogPageState();
}

class _AutoLogPageState extends State<AutoLogPage> {
  bool onlyBad = false;
  String kindF = 'all'; // all | auto | manual | chain

  static String _kindLabel(String k) =>
      k == 'chain' ? 'فحص شامل' : (k == 'manual' ? 'يدوي' : 'تلقائي');

  @override
  void initState() {
    super.initState();
    loadAutoLog();
    autoLogTick.addListener(_onTick);
  }

  static String _hm(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  void _onTick() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    autoLogTick.removeListener(_onTick);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    bool today(DateTime a) =>
        a.year == now.year && a.month == now.month && a.day == now.day;
    final list = autoLogG
        .where(
          (e) =>
              !e.resolved && // v101: اللي اتوافق على كروته مبيظهرش
              (!onlyBad || e.bad) &&
              (kindF == 'all' || e.kind == kindF),
        )
        .toList();
    final todayAll = autoLogG.where((e) => today(e.t)).toList();
    final todayBad = todayAll.where((e) => e.bad && !e.resolved).length;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 54,
        title: w.Text(tr('سجل الفحص')),
        actions: [
          const HeaderButtons(),
          IconButton(
            tooltip: tr('مشاركة السجل'),
            icon: const Icon(Icons.ios_share),
            onPressed: () async {
              final m = ScaffoldMessenger.of(context);
              try {
                final b = StringBuffer('===== سجل الفحص =====\n');
                for (final e in autoLogG) {
                  b.writeln(
                    '[${e.t.toIso8601String().substring(0, 19).replaceFirst('T', ' ')}] '
                    '(${e.tab == 'mach' ? 'إيصالات الدفع' : 'التقفيل'} / ${_kindLabel(e.kind)}) ${e.title}'
                    '${e.text.isEmpty ? '' : '\n    ${e.text.replaceAll('\n', '\n    ')}'}',
                  );
                }
                final d = File('$baseDir/id_debug.txt');
                if (d.existsSync())
                  b.write('\n===== تفاصيل فنية =====\n${d.readAsStringSync()}');
                final out = File('$baseDir/scan_log.txt');
                out.writeAsStringSync(b.toString());
                await Share.shareXFiles([
                  XFile(out.path, mimeType: 'text/plain'),
                ], text: 'سجل الفحص');
              } catch (_) {
                m.showSnackBar(
                  const SnackBar(
                    content: Text('مفيش سجل لسه. شغّل الفحص الأول.'),
                  ),
                );
              }
            },
          ),
          IconButton(
            tooltip: tr('مسح السجل'),
            icon: const Icon(Icons.delete_outline),
            onPressed: autoLogG.isEmpty
                ? null
                : () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (c) => AlertDialog(
                        title: const Text('مسح السجل؟'),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(c, false),
                            child: const Text('إلغاء'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(c, true),
                            child: const Text('مسح'),
                          ),
                        ],
                      ),
                    );
                    if (ok == true) {
                      autoLogG.clear();
                      _saveAutoLog();
                      if (mounted) setState(() {});
                    }
                  },
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
            child: Row(
              children: [
                Expanded(
                  child: w.Text(
                    tr(
                      'النهارده: ${todayAll.length} سجل • $todayBad فيهم مشاكل',
                    ),
                  ),
                ),
                FilterChip(
                  label: const Text('مشاكل بس'),
                  selected: onlyBad,
                  onSelected: (v) => setState(() => onlyBad = v),
                ),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                for (final k in const ['all', 'manual', 'auto', 'chain'])
                  Padding(
                    padding: const EdgeInsetsDirectional.only(end: 6),
                    child: ChoiceChip(
                      label: Text(k == 'all' ? 'الكل' : _kindLabel(k)),
                      selected: kindF == k,
                      onSelected: (_) => setState(() => kindF = k),
                    ),
                  ),
              ],
            ),
          ),
          Expanded(
            child: list.isEmpty
                ? const Center(child: Text('مفيش سجلات لسه.'))
                : ListView.separated(
                    itemCount: list.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (c, i) {
                      final e = list[i];
                      final d = today(e.t) ? '' : '${e.t.day}/${e.t.month}  ';
                      return ListTile(
                        leading: e.title.startsWith('▶')
                            ? Icon(
                                Icons.play_circle_outline,
                                color: Theme.of(context)
                                    .colorScheme
                                    .onSurfaceVariant,
                              )
                            : (e.title.startsWith('⏹')
                                  ? Icon(
                                      Icons.stop_circle_outlined,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    )
                                  : Icon(
                                      e.bad
                                          ? Icons.warning_amber
                                          : Icons.check_circle,
                                      color: e.bad
                                          ? _tone(context, kReviewTone)
                                          : _tone(context, kOk),
                                    )),
                        title: w.Text(
                          tr(e.title),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: w.Text(
                          '$d${_hm(e.t)} • ${tr(e.tab == 'mach' ? 'إيصالات الدفع' : 'التقفيل')} • ${tr(_kindLabel(e.kind))}'
                          '${e.text.isEmpty ? '' : '\n${tr(e.text)}'}',
                        ),
                        isThreeLine: e.text.isNotEmpty,
                        trailing: e.payload != null
                            ? const Icon(Icons.chevron_left)
                            : null,
                        onTap: e.payload == null
                            ? null
                            : () {
                                Navigator.of(context).pop();
                                requestOpenG(e.payload!);
                              },
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

String todayToken() {
  final n = DateTime.now();
  return '${n.day}.${n.month}';
}

String _normAr(String s) => s
    .replaceAll(RegExp('[أإآ]'), 'ا')
    .replaceAll('ة', 'ه')
    .replaceAll('ى', 'ي')
    .toLowerCase();

// ملف PDF اسمه "الاسكندريه + تاريخ النهارده" (بيقبل 5.11 / 05.11 / 5-11 / 5_11)
bool isTodayAlexPdf(String path) {
  final name = _normAr(baseName(path));
  if (!name.endsWith('.pdf')) return false;
  if (!name.contains('اسكندري')) return false;
  final n = DateTime.now();
  final re = RegExp('(?<!\\d)0?${n.day}[._\\- ]0?${n.month}(?!\\d)');
  return re.hasMatch(name);
}

List<File> findTodayAlexPdfs(List<String> dirs) {
  final out = <File>[];
  final seen = <String>{};
  for (final d in dirs) {
    if (d == outputDir) continue; // ما نقراش الملفات اللي التطبيق نفسه طلّعها
    try {
      final dir = Directory(d);
      if (!dir.existsSync()) continue;
      for (final e in dir.listSync().whereType<File>()) {
        if (isTodayAlexPdf(e.path) && seen.add(e.path)) out.add(e);
      }
    } catch (_) {}
  }
  out.sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
  return out;
}

// ───────────────────── نموذج الإيصال ─────────────────────
class ReceiptItem {
  String path;
  String? tid;
  int? orderNum;
  int? row;
  String? unitName;
  double amount;
  String? date;
  String key; // اسم الملف الأصلي + حجمه (لحفظ التصحيحات اليدوية)
  bool ok; // المبلغ مؤكد؟
  String how; // terminal | fuzzy | name/merchant | auto-number | conflict | extra-batch | manual
  List<double> batches;
  int? suffix;
  String? origTid;
  bool conflict;
  bool skip;
  double? alt; // قراءة تانية مختلفة للمبلغ (للمراجعة)
  bool dupSuspect; // مشكوك إنه مكرر: بيدخل المراجعة ومش بيتحسب لحد ما تقرر
  bool userExcluded; // انت استبعدته في المراجعة
  String? dupDecision; // 'keep' | 'drop' (قرارك بيتحفظ للمرة الجاية)
  int? dupOf; // رقم الماكينة اللي شبهه
  String? unusual; // إجمالي بعيد عن المعتاد (للمراجعة)
  bool
  ignoredDoc; // صورة اتجاهلها التطبيق (شكلها إيصال دفع/مستند): بتدخل المراجعة
  String? ign; // 'keep' | 'drop' قرارك في الصورة المتجاهلة
  bool dateOdd; // تاريخه مختلف عن أغلب الإيصالات
  String? dateMain; // التاريخ الأغلب
  String? dateFix; // التاريخ اللي انت أكدته
  int? txn; // عدد معاملات الباتش المقروء من إيصال الإقفال
  bool reprintSummary;
  bool missingBatchClosed;
  List<double> cands =
      <double>[]; // مبالغ مقترحة من الإيصال (للاختيار في المراجعة)
  String? multiNote; // v97: كذا باتش في نفس الصورة
  String? nearNote; // v102: رقم الماكينة قريب من ماكينة معروفة

  ReceiptItem({
    required this.path,
    this.tid,
    this.orderNum,
    this.row,
    this.unitName,
    this.amount = 0.0,
    this.date,
    this.key = '',
    this.ok = false,
    this.how = 'none',
    List<double>? batches,
    this.suffix,
    this.origTid,
    this.conflict = false,
    this.skip = false,
    this.alt,
    this.dupSuspect = false,
    this.userExcluded = false,
    this.dupDecision,
    this.dupOf,
    this.ignoredDoc = false,
    this.ign,
    this.dateOdd = false,
    this.reprintSummary = false,
    this.missingBatchClosed = false,
  }) : batches = batches ?? <double>[];

  Map<String, dynamic> toJson() => {
    'path': path,
    'tid': tid,
    'on': orderNum,
    'row': row,
    'unit': unitName,
    'amt': amount,
    'date': date,
    'key': key,
    'ok': ok,
    'how': how,
    'bat': batches,
    'sfx': suffix,
    'otid': origTid,
    'conf': conflict,
    'skip': skip,
    'alt': alt,
    'dup': dupSuspect,
    'ux': userExcluded,
    'dd': dupDecision,
    'dof': dupOf,
    'unu': unusual,
    'igd': ignoredDoc,
    'ign': ign,
    'dodd': dateOdd,
    'dmain': dateMain,
    'dfix': dateFix,
    'txn': txn,
    'rep': reprintSummary,
    'nobc': missingBatchClosed,
    'cands': cands,
    if (multiNote != null) 'mn': multiNote,
    if (nearNote != null) 'nn': nearNote,
  };

  static ReceiptItem fromJson(Map m) {
    final it = ReceiptItem(
      path: (m['path'] as String?) ?? '',
      tid: m['tid'] as String?,
      orderNum: (m['on'] as num?)?.toInt(),
      row: (m['row'] as num?)?.toInt(),
      unitName: m['unit'] as String?,
      amount: ((m['amt'] as num?) ?? 0).toDouble(),
      date: m['date'] as String?,
      key: (m['key'] as String?) ?? '',
      ok: m['ok'] == true,
      how: (m['how'] as String?) ?? 'none',
      batches: ((m['bat'] as List?) ?? const [])
          .map((e) => (e as num).toDouble())
          .toList(),
      suffix: (m['sfx'] as num?)?.toInt(),
      origTid: m['otid'] as String?,
      conflict: m['conf'] == true,
      skip: m['skip'] == true,
      alt: (m['alt'] as num?)?.toDouble(),
      dupSuspect: m['dup'] == true,
      userExcluded: m['ux'] == true,
      dupDecision: m['dd'] as String?,
      dupOf: (m['dof'] as num?)?.toInt(),
      ignoredDoc: m['igd'] == true,
      ign: m['ign'] as String?,
      dateOdd: m['dodd'] == true,
      reprintSummary: m['rep'] == true,
      missingBatchClosed: m['nobc'] == true,
    );
    it.unusual = null; // v101: تنبيه المتوسط اتشال - النتايج القديمة المحفوظة مبتظهروش
    it.dateMain = m['dmain'] as String?;
    it.dateFix = m['dfix'] as String?;
    it.txn = (m['txn'] as num?)?.toInt();
    it.cands = ((m['cands'] as List?) ?? const [])
        .map((e) => (e as num).toDouble())
        .toList();
    it.multiNote = m['mn'] as String?;
    it.nearNote = m['nn'] as String?;
    return it;
  }

  // داخل في الإجماليات والـ PDF؟
  bool get counts => !skip && !dupSuspect && !userExcluded && !ignoredDoc;

  // الماكينة/الوحدة متحددة بطريقة مش مؤكدة (تلقائي / بالاسم فقط)
  bool get weakId =>
      !(how == 'terminal' ||
          how == 'new-terminal' ||
          how == 'fuzzy' ||
          how == 'manual' ||
          how == 'extra-batch');

  bool get needsReview =>
      ignoredDoc ||
      dupSuspect ||
      dateOdd ||
      reprintSummary ||
      missingBatchClosed ||
      (!userExcluded &&
          (amount <= 0 ||
              row == null ||
              !ok ||
              alt != null ||
              unusual != null ||
              weakId));
}

// ───────────────────── نتايج قايمة التقفيل (بتفضل محفوظة حتى لو قفلت التطبيق) ─────────────────────
final String closingStatePath = '$baseDir/.app_closing.json';

// لو true: الإكسيل / الـ PDF مش بيتعملوا لحد ما كل الإيصالات اللي محتاجة مراجعة (باتش غلط، ماكينة أو مبلغ
// مش متحدد، مشكوك فيه...) تتصحح. غيّر أي واحدة لـ false لو عايز الملف ده يتعمل في كل الأحوال.
// v111 (أحمد 2026-12-08): الإكسيل والـ PDF بيتعملوا دايماً حتى لو فيه إيصالات محتاجة مراجعة،
// وبيتعملوا تاني تلقائي بعد كل تصحيح في المراجعة.
const bool kHoldExcelUntilReviewed = false;
const bool kHoldPdfUntilReviewed = false;

void saveClosingState({
  required List<ReceiptItem> items,
  required List<SysTotal> sys,
  required List<int> missing,
  required List<String> warnings,
  required List<String> excludedPay,
  required String sourceNote,
}) {
  try {
    if (items.isEmpty && sys.isEmpty)
      return; // ما نمسحش آخر نتيجة محفوظة بقايمة فاضية
    final tmp = File('$closingStatePath.tmp')..createSync(recursive: true);
    tmp.writeAsStringSync(
      jsonEncode({
        'v': 1,
        'items': items.map((e) => e.toJson()).toList(),
        'sys': sys.map((e) => e.toJson()).toList(),
        'missing': missing,
        'warnings': warnings,
        'excludedPay': excludedPay,
        'sourceNote': sourceNote,
        'ts': DateTime.now().millisecondsSinceEpoch,
      }),
    );
    tmp.renameSync(
      closingStatePath,
    ); // كتابة آمنة: لو التطبيق اتقفل في النص الملف القديم يفضل سليم
  } catch (_) {}
}

Map<String, dynamic>? loadClosingState() {
  try {
    final f = File(closingStatePath);
    if (!f.existsSync()) return null;
    return Map<String, dynamic>.from(jsonDecode(f.readAsStringSync()) as Map);
  } catch (_) {
    return null;
  }
}

void deleteClosingState() {
  try {
    final f = File(closingStatePath);
    if (f.existsSync()) f.deleteSync();
  } catch (_) {}
}

// Repeated scans reuse the selected output. Never overwrite an existing PDF.
Map<String, dynamic> _pdfRecords() {
  try {
    return Map<String, dynamic>.from(
      jsonDecode(File('$baseDir/.pdf_outputs.json').readAsStringSync()),
    );
  } catch (_) {
    return {};
  }
}

List<ReceiptItem> mergeReviewedReceipts(
  List<ReceiptItem> fresh,
  List<ReceiptItem> previous,
) {
  final result = List<ReceiptItem>.from(fresh);
  for (final old in previous) {
    if (!File(old.path).existsSync()) continue;
    if (result.any(
      (x) =>
          (old.key.isNotEmpty && x.key == old.key) ||
          sourceIdentity(x.path) == sourceIdentity(old.path),
    ))
      continue;
    result.add(old);
  }
  return result;
}

String pdfInputSignature(List<ReceiptItem> items) {
  for (final r in items) {
    pdfImageSelection(r.path);
  }
  final rows = [
    for (final r in items)
      jsonEncode({
        'image': sourceIdentity(r.path),
        'imageModified': File(r.path)
            .statSync()
            .modified
            .microsecondsSinceEpoch,
        'amount': r.amount,
        'machine': r.tid,
        'date': r.date,
        'crop': cropRecord(r.path),
        'selected': [
          for (final p in pdfImageSelection(r.path).pages)
            [p, sourceIdentity(p)],
        ],
        'choiceRequired': pdfImageSelection(r.path).needsChoice,
        'legacy': cropNeedsReview(r.path),
        'merge': mergeOf(r.path),
      }),
  ]..sort();
  return jsonEncode({
    'algorithm': kCropVersion,
    'imagePolicy': 'manual-only-v1',
    'rows': rows,
  });
}

String? reusablePdf(String logical, String input) {
  final record = _pdfRecords()[logical];
  if (record is Map &&
      record['input'] == input &&
      record['path'] == logical &&
      record['policy'] == 'manual-only-v1' &&
      File(logical).existsSync() &&
      record['outputIdentity'] == sourceIdentity(logical) &&
      record['outputModified'] ==
          File(logical).statSync().modified.microsecondsSinceEpoch)
    return record['path'];
  return null;
}

bool recordPdf(String logical, String input, String selected) {
  try {
    final records = _pdfRecords();
    records[logical] = {
      'input': input,
      'path': selected,
      'policy': 'manual-only-v1',
      'outputIdentity': sourceIdentity(selected),
      'outputModified': File(selected)
          .statSync()
          .modified
          .microsecondsSinceEpoch,
    };
    final f = File('$baseDir/.pdf_outputs.json.tmp')
      ..createSync(recursive: true);
    f.writeAsStringSync(jsonEncode(records), flush: true);
    f.renameSync('$baseDir/.pdf_outputs.json');
    return true;
  } catch (_) {
    return false;
  }
}

final Map<String, Future<void>> _pdfWriteLocks = {};
final Map<String, List<String>> pdfCleanupWarnings = {};
Future<T> _withPdfWriteLock<T>(String logical, Future<T> Function() run) async {
  final previous = _pdfWriteLocks[logical] ?? Future<void>.value();
  final done = Completer<void>();
  _pdfWriteLocks[logical] = done.future;
  try {
    await previous;
    return await run();
  } finally {
    done.complete();
    if (identical(_pdfWriteLocks[logical], done.future))
      _pdfWriteLocks.remove(logical);
  }
}

void cleanupOldReportVersions(String logical) {
  final failures = <String>[];
  final name = baseName(logical);
  if (!File(logical).existsSync() || !_hasPdfHeader(File(logical))) return;
  if (_isAppReportName(name) &&
      !RegExp(r'_v\d+\.pdf$', caseSensitive: false).hasMatch(name)) {
    final stem = name.substring(0, name.length - 4);
    final family = RegExp(
      '^${RegExp.escape(stem)}_v[1-9][0-9]*\\.pdf\$',
      caseSensitive: false,
    );
    try {
      for (final f in File(
        logical,
      ).parent.listSync(followLinks: false).whereType<File>()) {
        if (!family.hasMatch(baseName(f.path))) continue;
        try {
          f.deleteSync();
        } catch (_) {
          failures.add(baseName(f.path));
        }
      }
    } catch (_) {
      failures.add('تعذّر فحص النسخ القديمة');
    }
  }
  pdfCleanupWarnings[logical] = failures;
}

String commitReceiptPdfBytes(
  String logical,
  Uint8List bytes,
  String input, {
  bool Function()? stillCurrent,
}) {
  if (bytes.length < 12 ||
      ascii.decode(bytes.sublist(0, 5), allowInvalid: true) != '%PDF-' ||
      !ascii
          .decode(
            bytes.sublist(math.max(0, bytes.length - 40)),
            allowInvalid: true,
          )
          .contains('%%EOF')) {
    throw StateError('ملف PDF الجديد غير مكتمل. آخر ملف ناجح ما اتغيّرش.');
  }
  final output = File(logical);
  output.parent.createSync(recursive: true);
  final tag = '${DateTime.now().microsecondsSinceEpoch}_${++_manualScanSerial}';
  final temp = File('${output.parent.path}/.${baseName(logical)}.part.$tag');
  final backup = File(
    '${output.parent.path}/.${baseName(logical)}.previous.$tag',
  );
  var replaced = false, success = false;
  try {
    temp.writeAsBytesSync(bytes, flush: true);
    if (output.existsSync()) output.copySync(backup.path);
    if (stillCurrent != null && !stillCurrent()) {
      throw StateError(
        'اختيارات المراجعة اتغيّرت أثناء تجهيز الـ PDF. أعد التجهيز؛ آخر ملف ناجح محفوظ.',
      );
    }
    temp.renameSync(logical);
    replaced = true;
    if (!recordPdf(logical, input, logical)) {
      throw FileSystemException('تعذّر حفظ سجل نتيجة الـ PDF', logical);
    }
    success = true;
  } catch (e) {
    if (backup.existsSync()) {
      try {
        backup.copySync(logical);
      } catch (_) {
        throw FileSystemException(
          'تعذّر الاستبدال. آخر نسخة ناجحة محفوظة هنا',
          backup.path,
        );
      }
    } else if (replaced) {
      try {
        output.deleteSync();
      } catch (_) {}
    }
    rethrow;
  } finally {
    try {
      if (temp.existsSync()) temp.deleteSync();
    } catch (_) {}
    if (success || !replaced) {
      try {
        if (backup.existsSync()) backup.deleteSync();
      } catch (_) {}
    }
  }
  cleanupOldReportVersions(logical);
  return logical;
}

Future<String?> buildReceiptPdf(
  List<ReceiptItem> items,
  File out, {
  void Function(int)? onProgress,
}) => _withPdfWriteLock(out.path, () async {
  var pageNo = 0;
  final logical = out.path, input = pdfInputSignature(items);
  for (final r in items) {
    selectedPdfPages(r.path);
  }
  final reused = reusablePdf(logical, input);
  if (reused != null) {
    cleanupOldReportVersions(logical);
    return reused;
  }
  final pdf = pw.Document();
  var pages = 0;
  // الصور المضمومة: الصورة المضيفة بتاخدها جنبها في نفس الصفحة، والمضمومة مبتطلعش صفحة لوحدها
  final mergeMap = {for (final r in items) baseName(r.path): mergeOf(r.path)};
  final byBase = <String, ReceiptItem>{
    for (final x in items) baseName(x.path): x,
  };
  final mergedOf = <String, List<ReceiptItem>>{};
  final hidden = <String>{};
  for (final r in items) {
    final names = mergeMap[baseName(r.path)];
    if (names == null) continue;
    for (final nm in names) {
      final m = byBase[nm.toString()];
      if (m == null || identical(m, r)) continue;
      (mergedOf[baseName(r.path)] ??= <ReceiptItem>[]).add(m);
      hidden.add(nm.toString());
    }
  }
  hidden.removeAll(mergedOf.keys); // مضيف مبيتخبّاش (يمنع الدوران)
  Future<List<String>> pagesOf(String path) async => selectedPdfPages(path);

  for (final r in items) {
    pageNo++;
    onProgress?.call(pageNo);
    if (hidden.contains(baseName(r.path))) continue;
    if (!File(r.path).existsSync()) continue;
    var srcs = selectedPdfPages(r.path);
    for (final mi in mergedOf[baseName(r.path)] ?? const <ReceiptItem>[]) {
      if (File(mi.path).existsSync())
        srcs = [...srcs, ...await pagesOf(mi.path)];
    }
    // أكتر من باتش في نفس الصورة: صفحة واحدة والباتشات جنب بعض (شمال ليمين زي ما هما في الصورة)
    if (srcs.length > 1) {
      try {
        final ims = <pw.MemoryImage>[];
        final dims = <List<int>>[];
        for (final p in srcs) {
          final b = File(p).readAsBytesSync();
          final d = _jpegSize(b);
          if (d == null) throw Exception('not jpeg');
          ims.add(pw.MemoryImage(b));
          dims.add(d);
        }
        const mg = 6.0, gap = 8.0;
        final n = ims.length;
        final pageW = 420.0 + 140.0 * (n - 1);
        final contentW = pageW - 2 * mg - gap * (n - 1);
        final sumW = dims.fold<int>(0, (a, d) => a + d[0]);
        final k = contentW / sumW;
        final maxH = dims.map((d) => d[1] * k).reduce((a, b) => a > b ? a : b);
        pdf.addPage(
          pw.Page(
            pageFormat: PdfPageFormat(pageW, maxH + 2 * mg),
            margin: const pw.EdgeInsets.all(mg),
            build: (pw.Context ctx) => pw.Directionality(
              textDirection: pw.TextDirection.ltr,
              child: pw.Row(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < n; i++) ...[
                    if (i > 0) pw.SizedBox(width: gap),
                    pw.SizedBox(
                      width: dims[i][0] * k,
                      height: dims[i][1] * k,
                      child: pw.Image(ims[i], fit: pw.BoxFit.fill),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
        pages++;
        continue;
      } catch (_) {
        // لو فشل التركيب نرجع للطريقة القديمة: صفحة لكل باتش
      }
    }
    for (final p in srcs) {
      try {
        final bytes = File(p).readAsBytesSync();
        final imgWidget = pw.MemoryImage(bytes);
        final sz = kFitPageToReceipt ? _jpegSize(bytes) : null;
        if (sz != null) {
          // صفحة بنسبة الباتش نفسه: العرض ثابت والارتفاع على قد الصورة
          const pageW = 420.0, mg = 6.0;
          final pageH = (pageW - 2 * mg) * sz[1] / sz[0] + 2 * mg;
          pdf.addPage(
            pw.Page(
              pageFormat: PdfPageFormat(pageW, pageH),
              margin: const pw.EdgeInsets.all(mg),
              build: (pw.Context ctx) =>
                  pw.Center(child: pw.Image(imgWidget, fit: pw.BoxFit.contain)),
            ),
          );
        } else {
          pdf.addPage(
            pw.Page(
              pageFormat: PdfPageFormat.a4,
              margin: const pw.EdgeInsets.all(20),
              build: (pw.Context ctx) =>
                  pw.Center(child: pw.Image(imgWidget, fit: pw.BoxFit.contain)),
            ),
          );
        }
        pages++;
      } catch (e) {
        throw StateError(
          'تعذّر إضافة صورة إلى الـ PDF: ${baseName(p)}. آخر نتيجة ناجحة محفوظة.',
        );
      }
    }
  }
  if (pages == 0) return null;
  final bytes = await pdf.save();
  return commitReceiptPdfBytes(
    logical,
    bytes,
    input,
    stillCurrent: () => pdfInputSignature(items) == input,
  );
});

// ───────────────────── v115: حفظ آمن لملفات التطبيق ─────────────────────
// كل ملف إعدادات/تصحيحات/ماكينات بيتكتب في ملف مؤقت الأول (flush) وبعدين rename،
// وقبلها النسخة السليمة اللي فاتت بتتنسخ لـ «.bak». لو الملف اتبوظ (التطبيق اتقفل وهو بيكتب)
// بيتقرا من «.bak». ولو الاتنين بايظين، الملف البايظ بيتحفظ «.bad» قبل أي حفظ جديد —
// يعني عمرنا ما بنكتب فوق بيانات فشلنا نقراها.
final Set<String> _jsonMainBad = <String>{};

Object? readJsonSafe(String path) {
  final f = File(path);
  if (!f.existsSync()) {
    _jsonMainBad.remove(path);
    // الأساسي مش موجود (أول مرة) — لو فيه .bak (اتمسح بالغلط) نرجع منه
    final b = File('$path.bak');
    if (!b.existsSync()) return null;
    try {
      return jsonDecode(b.readAsStringSync());
    } catch (_) {
      return null;
    }
  }
  try {
    final v = jsonDecode(f.readAsStringSync());
    _jsonMainBad.remove(path);
    return v;
  } catch (e) {
    _jsonMainBad.add(path);
    _dbg('safe-json: ${baseName(path)} بايظ ($e) — بقرا من .bak');
    try {
      final b = File('$path.bak');
      if (b.existsSync()) return jsonDecode(b.readAsStringSync());
    } catch (e2) {
      _dbg('safe-json: ${baseName(path)}.bak بايظ برضه ($e2)');
    }
    return null;
  }
}

bool writeJsonSafe(String path, Object? obj) {
  try {
    final f = File(path);
    f.parent.createSync(recursive: true);
    final tmp = File('$path.tmp');
    tmp.writeAsStringSync(jsonEncode(obj), flush: true);
    if (f.existsSync()) {
      if (_jsonMainBad.contains(path)) {
        // الأساسي بايظ: نحتفظ بيه «.bad» ونسيب الـ .bak السليم زي ما هو
        try {
          f.renameSync('$path.bad');
        } catch (_) {}
      } else {
        try {
          f.copySync('$path.bak');
        } catch (_) {}
      }
    }
    tmp.renameSync(path);
    _jsonMainBad.remove(path);
    return true;
  } catch (e) {
    _dbg('safe-json save error ${baseName(path)}: $e');
    return false;
  }
}

// ───────────────────── التصحيحات اليدوية (بتفضل محفوظة) ─────────────────────
final String fixPath = '$baseDir/.app_fix.json';

Map<String, dynamic> loadFixes() {
  final v = readJsonSafe(fixPath);
  if (v is Map) return Map<String, dynamic>.from(v);
  return <String, dynamic>{};
}

void saveFix(ReceiptItem item) {
  if (item.key.isEmpty) {
    try {
      item.key = '${baseName(item.path)}:${File(item.path).lengthSync()}';
    } catch (_) {
      return;
    }
  }
  try {
    final m = loadFixes();
    final record = <String, dynamic>{
      'val': item.amount,
      'cands': item.cands,
      'alt': item.alt,
      'tid': item.tid,
      if (item.dupDecision != null) 'dup': item.dupDecision,
      if (item.ign != null) 'ign': item.ign,
      if (item.dateFix != null) 'date': item.dateFix,
      'rep': item.reprintSummary,
      'nobc': item.missingBatchClosed,
      'ux': item.userExcluded, // v107: «غلط»/«صح» اليدوي بيفضل محفوظ مع كل إعادة فحص
    };
    m[item.key] = record;
    try {
      m['${baseName(item.path)}:${File(item.path).lengthSync()}'] = record;
    } catch (_) {}
    final identity = sourceIdentity(item.path);
    if (identity.isNotEmpty) m['image:$identity'] = record;
    writeJsonSafe(fixPath, m);
  } catch (_) {}
}

void applyReceiptFix(ReceiptItem item, Map<String, dynamic> fixes, String key) {
  final fx = fixes[key] ?? fixes['image:${sourceIdentity(item.path)}'];
  if (fx is Map) {
    final v = fx['val'];
    if (v is num && v > 0) {
      if ((round2(v.toDouble()) - item.amount).abs() >= 0.005) {
        item.multiNote = null;
      }
      item.amount = round2(v.toDouble());
      item.batches = [item.amount];
    }
    final ft = fx['tid'];
    if (ft is String && terminals.containsKey(ft)) {
      final t = tidAlias[ft] ?? ft;
      final info = terminals[t]!;
      item.tid = t;
      item.orderNum = info.orderNum;
      item.row = info.excelRow;
      item.unitName = info.unitName;
    }
    item.ok = true;
    if (fx['cands'] is List)
      item.cands = [
        for (final c in fx['cands'])
          if (c is num) c.toDouble(),
      ];
    item.alt = (fx['alt'] as num?)?.toDouble();
    item.how = 'manual';
    final dd = fx['dup'];
    if (dd is String) item.dupDecision = dd;
    final ig = fx['ign'];
    if (ig is String) item.ign = ig;
    final fd = fx['date'];
    if (fd is String) {
      item.date = fd;
      item.dateFix = fd;
    }
    if (fx['rep'] == true || fx['rep'] == false)
      item.reprintSummary = fx['rep'];
    if (fx['nobc'] == true || fx['nobc'] == false)
      item.missingBatchClosed = fx['nobc'];
    // v107: «غلط» اللي اخترته بإيدك بيفضل «غلط» بعد أي إعادة فحص/فحص الكل/فتح التطبيق، لحد ما تدوس «صح»
    if (fx['ux'] == true) {
      item.userExcluded = true;
      item.ok = false;
    } else if (fx['ux'] == false) {
      item.userExcluded = false;
    }
  }
}

void saveSysFix(SysTotal value) {
  if (value.file.isEmpty) return;
  try {
    final m = loadFixes();
    final record = {
      'tid': value.tid,
      'amt': value.amount,
      // الأعداد بتتحفظ برضه علشان الحفظ اليدوي ميرجّعش العدد القديم (زي 19 بدل 79)
      'tx': value.txn,
      'ta': value.txnAll,
      'cnt': true,
      if (value.reviewedMsg != null) 'rv': value.reviewedMsg,
      if (value.manualTotal != null) 'mt': value.manualTotal,
    };
    m['sys:${value.file}'] = record;
    final path = _sysImagePath(value);
    if (path != null) m['sysimage:${sourceIdentity(path)}'] = record;
    writeJsonSafe(fixPath, m);
  } catch (_) {}
}

void applySysFix(SysTotal s) {
  final saved = loadFixes();
  final path = _sysImagePath(s);
  final fx =
      saved['sys:${s.file}'] ??
      (path == null ? null : saved['sysimage:${sourceIdentity(path)}']);
  if (fx is! Map) return;
  final t = fx['tid'];
  if (t is String && terminals.containsKey(t)) {
    s.tid = t;
    s.manual = true;
  }
  final a = fx['amt'];
  if (a is num && a > 0) {
    s.amount = round2(a.toDouble());
    s.manual = true;
  }
  if (fx['rv'] is String) s.reviewedMsg = fx['rv'] as String;
  if (fx['mt'] is num) s.manualTotal = (fx['mt'] as num).toInt();
  if (fx['cnt'] == true) {
    final stx = (fx['tx'] as num?)?.toInt();
    final sta = (fx['ta'] as num?)?.toInt();
    // v113: عدد محفوظ = يغلب. محفوظ فاضي (كان متناقض وقت الحفظ) ما يمسحش قراءة جديدة متأكدة بالحساب.
    if (stx != null || s.txn == null) {
      s.txn = stx;
      s.txnAll = sta;
    }
  }
}

// صورة كان التطبيق متجاهلها: ادخلها كباتش (هتكمّل المبلغ والماكينة بإيدك)
void keepIgnored(ReceiptItem it) {
  try {
    if (!it.path.startsWith('$rawImagesDir/')) {
      Directory(rawImagesDir).createSync(recursive: true);
      final dst = '$rawImagesDir/wa_${baseName(it.path)}';
      if (!File(dst).existsSync()) File(it.path).copySync(dst);
      it.path = dst;
    }
  } catch (_) {}
  it.ignoredDoc = false;
  it.userExcluded = false;
  it.ign = 'keep';
  saveFix(it);
}

// احتساب إيصال (مشكوك أو مستبعد) كباتش إضافي للماكينة
void keepAsExtraBatch(ReceiptItem it, List<ReceiptItem> all) {
  var k = 2;
  bool used(int n) => all.any(
    (x) =>
        !identical(x, it) &&
        !x.skip &&
        x.counts &&
        x.orderNum == it.orderNum &&
        (x.suffix ?? 1) == n,
  );
  while (used(k)) {
    k++;
  }
  it.suffix = k;
  it.how = 'extra-batch';
  it.dupSuspect = false;
  it.userExcluded = false;
  it.dupDecision = 'keep';
  try {
    final cut = it.path.lastIndexOf('/');
    final dot = it.path.lastIndexOf('.');
    final ext = dot > cut ? it.path.substring(dot) : '.jpg';
    final dst = '${it.path.substring(0, cut + 1)}${it.orderNum}_$k$ext';
    if (dst != it.path && !File(dst).existsSync()) {
      it.path = File(it.path).renameSync(dst).path;
    }
  } catch (_) {}
  saveFix(it);
}

// إجمالي ماكينة بعيد جداً عن متوسط الأيام اللي فاتت = غالباً قراءة غلط -> مراجعة
void checkUnusual(List<ReceiptItem> items, String reportDate) {
  for (final r in items) {
    r.unusual = null;
  }
  try {
    final cfg = _readCfg();
    final hist = <String, Map<String, dynamic>>{};
    final raw = cfg['hist'];
    if (raw is Map) {
      raw.forEach((k, v) {
        if (v is Map) hist[k.toString()] = Map<String, dynamic>.from(v);
      });
    }
    final today = <int, double>{};
    for (final r in items) {
      if (r.orderNum != null && r.amount > 0) {
        today[r.orderNum!] = (today[r.orderNum!] ?? 0) + r.amount;
      }
    }
    // v101: تنبيه «إجمالي الماكينة بعيد عن متوسط الأيام اللي فاتت» (أكتر أو أقل) اتشال بطلب أحمد.
    // مبقاش بيتحسب ولا بيظهر في إشعار/نتيجة/تقرير، ومش بيأثر على ⚠️. التاريخ بس بيتسجل زي ما كان.
    if (reportDate != 'اليوم') {
      hist[reportDate] = {for (final e in today.entries) '${e.key}': e.value};
      while (hist.length > 30) {
        hist.remove(hist.keys.first);
      }
      cfg['hist'] = hist;
      _writeCfg(cfg);
    }
  } catch (_) {}
}

// ⚡ عدّ متوازي (تجريبي): عدد الصفحات اللي بتتقرا مع بعض (recognizer لكل صفحة)
const int _kParWorkers = 2;
// 3 قرّايين بدل 2 (اختياري - مقفول افتراضياً): أسرع على الموبايلات القوية بس بياخد ذاكرة أكتر
bool par3Count = _loadBoolCfg('par3Count', false);
void setPar3Count(bool v) {
  par3Count = v;
  _saveCfgKey('par3Count', v);
}

int get _parWorkers => par3Count ? 3 : _kParWorkers;

// ───────── طرق العد (بتتحكم فيها من قايمة "طرق العد" في الشاشة) ─────────
int _loadIntCfg(String k, int d, int lo, int hi) {
  try {
    final v = _readCfg()[k];
    if (v is int && v >= lo && v <= hi) return v;
  } catch (_) {}
  return d;
}

bool _loadBoolCfg(String k, bool d) {
  try {
    final v = _readCfg()[k];
    if (v is bool) return v;
  } catch (_) {}
  return d;
}

void _saveCfgKey(String k, Object v) {
  try {
    final m = _readCfg();
    m[k] = v;
    _writeCfg(m);
  } catch (_) {}
}

// محرك العد: 0 = سريع متوازي (الأسرع - الافتراضي) • 1 = سريع عادي • 2 = دقيق (raster + شرائح، الأبطأ)
int countEngine = _loadIntCfg(
  'countEngine',
  0,
  0,
  1,
); // الدقيق (2) اتشال من الاختيارات: أبطأ ونتيجته غلط
bool get fastCount => countEngine != 2;
bool get parallelCount => countEngine == 0;
void setCountEngine(int e) {
  countEngine = e;
  _saveCfgKey('countEngine', e);
}

// الطريقة اللي منها العدد المعروض: 3 = تسلسل رأسي (الأساسية والافتراضية) • 2 = علامات الدفع بس • 1 = أكبر علامة
int countMethod = _loadIntCfg('countMethod', 3, 1, 3);
void setCountMethod(int m) {
  countMethod = m;
  _saveCfgKey('countMethod', m);
}

// إعادة فحص الصفحات المشكوك فيها (إزالة الخط الأحمر + عدّ المستطيلات)
// الافتراضي شغال: بيشتغل بس على الصفحات اللي طرق العد اختلفت فيها، فالملف السليم مبيعملش أي قراءة زيادة
bool redFixCount = _loadBoolCfg('redFixCount', true);
void setRedFixCount(bool v) {
  redFixCount = v;
  _saveCfgKey('redFixCount', v);
}

// حماية الزيادة: صفحة كاملة (مش آخر صفحة) عددها أكتر من باقي الصفحات بواحد والعلامات متفقة على العدد الأقل = الزيادة قراءة مكررة
// الافتراضي شغال: حسابات بس على أرقام موجودة أصلاً، من غير أي OCR زيادة
bool consensusGuard = _loadBoolCfg('consensusGuard', true);
void setConsensusGuard(bool v) {
  consensusGuard = v;
  _saveCfgKey('consensusGuard', v);
}

void resetCountDefaults() {
  setCountEngine(0);
  setCountMethod(3);
  setRedFixCount(true);
  setConsensusGuard(true);
  dualCount = false;
  _saveCfgKey('dualCount', false);
  setPar3Count(false);
}

// ترقية لمرة واحدة (countFixV2): الافتراضيات الأدق بتتفعّل حتى لو كانت القيم القديمة محفوظة من نسخة أقدم.
// لو المستخدم غيّر أي قيمة منهم بعد كده، اختياره بيتفضل محفوظ عادي.
void migrateCountDefaultsV2() {
  try {
    final m = _readCfg();
    if (m['countFixV2'] == true) return;
    m['countMethod'] = 3;
    m['redFixCount'] = true;
    m['consensusGuard'] = true;
    m['countFixV2'] = true;
    _writeCfg(m);
  } catch (_) {}
}

bool _loadDual() {
  try {
    return _readCfg()['dualCount'] == true; // الديفولت مقفول (الأسرع)
  } catch (_) {
    return false;
  }
}

// التدقيق المزدوج (اختياري، أبطأ شوية): قراءة تانية بصورة محسّنة لآخر صفحة في كل ملف (والصفحات المشكوك فيها)
bool dualCount = _loadDual();

// ⚠️ لازم تتنده من دالة top-level: لو Isolate.run اتكتبت جوه ميثود في الـ State، الـ closure بتشيل معاها
// الـ context كله (MResult + TextEditingController...) فالإرسال بيفشل والعد السريع بيقع على الطريقة البطيئة.

// بيطلّع صور الصفحات (JPEG) جاهزة من PDF ممسوح (CamScanner وغيره): من غير raster ولا PNG
List<List<int>> _pdfJpegRanges(Uint8List b) {
  final out = <List<int>>[];
  int find(String pat, int from) {
    final p = pat.codeUnits;
    final n = b.length - p.length;
    for (var i = from; i <= n; i++) {
      if (b[i] != p[0]) continue;
      var ok = true;
      for (var j = 1; j < p.length; j++) {
        if (b[i + j] != p[j]) {
          ok = false;
          break;
        }
      }
      if (ok) return i;
    }
    return -1;
  }

  var pos = 0;
  while (true) {
    final i = find('/DCTDecode', pos);
    if (i < 0) break;
    final sIdx = find('stream', i);
    if (sIdx < 0) break;
    var st = sIdx + 6;
    if (st < b.length && b[st] == 13) st++;
    if (st < b.length && b[st] == 10) st++;
    final e = find('endstream', st);
    if (e < 0) break;
    var en = e;
    while (en > st && (b[en - 1] == 10 || b[en - 1] == 13 || b[en - 1] == 32)) {
      en--;
    }
    if (en - st > 20000 &&
        b[st] == 0xFF &&
        b[st + 1] == 0xD8 &&
        b[en - 2] == 0xFF &&
        b[en - 1] == 0xD9) {
      out.add([st, en]);
    }
    pos = e + 9;
  }
  return out;
}

// ───────── خريطة صفحات الـ PDF: صورة JPEG لكل صفحة بترتيب الصفحات الحقيقي ─────────
// بنقرا شجرة الصفحات (/Pages → /Kids) وموارد كل صفحة (/XObject) علشان نعرف صورة كل صفحة بالظبط.
// لو الملف مضغوط بطريقة مش بنقراها (Object Streams) بنرجّع mapped=false وبيتستخدم الطريقة القديمة.

class A2RPdfPageMap {
  /// عدد الصفحات الحقيقي (0 = مش معروف)
  final int pageCount;

  /// لكل صفحة (بترتيب الصفحات): [بداية, نهاية] صورة الـ JPEG جوه الملف، أو null = الصفحة محتاجة تحويل (render)
  final List<List<int>?> pages;

  /// دوران كل صفحة (/Rotate)
  final List<int> rotate;

  /// true = الصفحات اتعرفت من شجرة الصفحات
  final bool mapped;
  A2RPdfPageMap(this.pageCount, this.pages, this.rotate, this.mapped);
}

class _PObj {
  final String dict;
  final int sStart, sEnd; // -1 لو مفيش stream
  _PObj(this.dict, this.sStart, this.sEnd);
}

bool _pdWs(int c) => c == 32 || c == 10 || c == 13 || c == 9 || c == 12 || c == 0;
bool _pdDigit(int c) => c >= 48 && c <= 57;

int _pdFind(Uint8List b, List<int> p, int from, [int? limit]) {
  final n = (limit ?? b.length) - p.length;
  for (var i = from; i <= n; i++) {
    if (b[i] != p[0]) continue;
    var ok = true;
    for (var j = 1; j < p.length; j++) {
      if (b[i + j] != p[j]) {
        ok = false;
        break;
      }
    }
    if (ok) return i;
  }
  return -1;
}

final List<int> _kObj = 'obj'.codeUnits;
final List<int> _kEndstream = 'endstream'.codeUnits;
final List<int> _kEndobj = 'endobj'.codeUnits;

/// نهاية القاموس << ... >> اللي بيبدأ عند [i] (بيتعامل مع القواميس المتداخلة والنصوص بين أقواس)
int _pdDictEnd(Uint8List b, int i) {
  var depth = 0;
  var k = i;
  while (k < b.length - 1) {
    final c = b[k];
    if (c == 40) {
      // ( نص )
      var par = 1;
      k++;
      while (k < b.length && par > 0) {
        if (b[k] == 92) {
          k += 2;
          continue;
        }
        if (b[k] == 40) par++;
        if (b[k] == 41) par--;
        k++;
      }
      continue;
    }
    if (c == 60 && b[k + 1] == 60) {
      depth++;
      k += 2;
      continue;
    }
    if (c == 62 && b[k + 1] == 62) {
      depth--;
      k += 2;
      if (depth == 0) return k;
      continue;
    }
    k++;
  }
  return -1;
}

/// كل الكائنات (رقم → قاموس + مكان الـ stream). null لو الملف مش مفهوم
Map<int, _PObj>? _pdObjects(Uint8List b) {
  final objs = <int, _PObj>{};
  var pos = 0;
  while (true) {
    final o = _pdFind(b, _kObj, pos);
    if (o < 0) break;
    pos = o + 3;
    // لازم "N G obj" ومش "endobj"
    if (o >= 3 &&
        b[o - 1] == 100 &&
        b[o - 2] == 110 &&
        b[o - 3] == 101) {
      continue; // endobj
    }
    if (o + 3 < b.length && !(_pdWs(b[o + 3]) || b[o + 3] == 60 || b[o + 3] == 91)) {
      continue;
    }
    var k = o - 1;
    if (k < 0 || !_pdWs(b[k])) continue;
    while (k >= 0 && _pdWs(b[k])) {
      k--;
    }
    if (k < 0 || !_pdDigit(b[k])) continue;
    while (k >= 0 && _pdDigit(b[k])) {
      k--;
    }
    if (k < 0 || !_pdWs(b[k])) continue;
    while (k >= 0 && _pdWs(b[k])) {
      k--;
    }
    if (k < 0 || !_pdDigit(b[k])) continue;
    final numEnd = k + 1;
    while (k >= 0 && _pdDigit(b[k])) {
      k--;
    }
    if (k >= 0 && !(_pdWs(b[k]) || b[k] == 62 || b[k] == 41 || b[k] == 93)) {
      continue;
    }
    final num = int.parse(String.fromCharCodes(b, k + 1, numEnd));
    var d = o + 3;
    while (d < b.length && _pdWs(b[d])) {
      d++;
    }
    if (d + 1 >= b.length || b[d] != 60 || b[d + 1] != 60) {
      // كائن مش قاموس (رقم/مصفوفة): نسجّله فاضي
      final eo = _pdFind(b, _kEndobj, d);
      objs[num] = _PObj('', -1, -1);
      if (eo < 0) break;
      pos = eo + 6;
      continue;
    }
    final de = _pdDictEnd(b, d);
    if (de < 0) return null;
    final dict = String.fromCharCodes(b, d, de);
    var s = de;
    while (s < b.length && _pdWs(b[s])) {
      s++;
    }
    var sStart = -1, sEnd = -1;
    if (s + 6 <= b.length &&
        b[s] == 115 &&
        b[s + 1] == 116 &&
        b[s + 2] == 114 &&
        b[s + 3] == 101 &&
        b[s + 4] == 97 &&
        b[s + 5] == 109) {
      var st = s + 6;
      if (st < b.length && b[st] == 13) st++;
      if (st < b.length && b[st] == 10) st++;
      // بنتخطّى البيانات بالطول المكتوب لو صح (علشان بايتات جوه الصورة متتقراش كأنها كائن)
      var e = -1;
      final lm = RegExp(r'/Length\s+(\d+)(?!\d)(?!\s+\d+\s+R)').firstMatch(dict);
      if (lm != null) {
        final len = int.parse(lm.group(1)!);
        var q = st + len;
        if (q <= b.length) {
          while (q < b.length && _pdWs(b[q])) {
            q++;
          }
          if (_pdFind(b, _kEndstream, q, q + 9 <= b.length ? q + 9 : b.length) == q) {
            e = q;
          }
        }
      }
      if (e < 0) e = _pdFind(b, _kEndstream, st);
      if (e < 0) return null;
      // نفس حدود الطريقة القديمة (_pdfJpegRanges): أول endstream بعد البداية، ونشيل المسافات
      final eOld = _pdFind(b, _kEndstream, st);
      var en = eOld;
      while (en > st && (b[en - 1] == 10 || b[en - 1] == 13 || b[en - 1] == 32)) {
        en--;
      }
      sStart = st;
      sEnd = en;
      pos = e + 9;
    } else {
      pos = s;
    }
    objs[num] = _PObj(dict, sStart, sEnd); // تحديث لاحق لنفس الرقم بيكسب
  }
  // كائنات جوه Object Streams (PDF 1.5+ مضغوط): القواميس بس (الصور دايماً برا)
  final inner = <int, _PObj>{};
  for (final o in objs.values) {
    if (o.sStart < 0 || !_pdIsType(o.dict, 'ObjStm')) continue;
    if (!o.dict.contains('/FlateDecode')) continue;
    if (o.dict.contains('/DecodeParms')) continue;
    final nM = RegExp(r'/N\s+(\d+)').firstMatch(o.dict);
    final fM = RegExp(r'/First\s+(\d+)').firstMatch(o.dict);
    if (nM == null || fM == null) continue;
    List<int> raw;
    try {
      raw = zlib.decode(Uint8List.sublistView(b, o.sStart, o.sEnd));
    } catch (_) {
      continue;
    }
    final n = int.parse(nM.group(1)!);
    final first = int.parse(fM.group(1)!);
    if (first > raw.length) continue;
    final head = String.fromCharCodes(raw, 0, first).trim().split(RegExp(r'\s+'));
    if (head.length < n * 2) continue;
    for (var k = 0; k < n; k++) {
      final on = int.tryParse(head[2 * k]);
      final off = int.tryParse(head[2 * k + 1]);
      if (on == null || off == null) continue;
      final st = first + off;
      final en = k + 1 < n ? first + (int.tryParse(head[2 * k + 3]) ?? 0) : raw.length;
      if (st < 0 || en > raw.length || en <= st) continue;
      inner[on] = _PObj(String.fromCharCodes(raw, st, en).trim(), -1, -1);
    }
  }
  inner.forEach((k, v) {
    objs.putIfAbsent(k, () => v);
  });
  return objs;
}

final RegExp _pdRef = RegExp(r'(\d+)\s+(\d+)\s+R');

/// قيمة مفتاح في قاموس: ref أو قاموس داخلي (نص) أو null
String? _pdVal(String dict, String key) {
  final m = RegExp('${RegExp.escape(key)}(?![A-Za-z])\\s*').firstMatch(dict);
  if (m == null) return null;
  final rest = dict.substring(m.end);
  final r = RegExp(r'^(\d+)\s+(\d+)\s+R').firstMatch(rest);
  if (r != null) return 'ref:${r.group(1)}';
  if (rest.startsWith('<<')) {
    final bb = Uint8List.fromList(rest.codeUnits.map((c) => c & 0xFF).toList());
    final e = _pdDictEnd(bb, 0);
    if (e < 0) return null;
    return rest.substring(0, e);
  }
  final t = RegExp(r'^[^/>\]\s][^/>\]]*').firstMatch(rest);
  return t?.group(0)?.trim();
}

String? _pdResolveDict(Map<int, _PObj> objs, String? v) {
  if (v == null) return null;
  if (v.startsWith('ref:')) return objs[int.parse(v.substring(4))]?.dict;
  return v;
}

bool _pdIsType(String dict, String t) =>
    RegExp('/Type\\s*/$t(?![A-Za-z])').hasMatch(dict);

bool _pdJpegOk(Uint8List b, int st, int en) =>
    st >= 0 &&
    en - st > 4 &&
    b[st] == 0xFF &&
    b[st + 1] == 0xD8 &&
    b[en - 2] == 0xFF &&
    b[en - 1] == 0xD9;

/// خريطة صفحات الملف. بترجع mapped=false لو مقدرناش نقرا الشجرة
A2RPdfPageMap a2rPdfPageMap(Uint8List b) {
  Map<int, _PObj>? objs;
  try {
    objs = _pdObjects(b);
  } catch (_) {
    objs = null;
  }
  if (objs == null || objs.isEmpty) return A2RPdfPageMap(0, const [], const [], false);
  // جذر الصفحات: من /Catalog (آخر تعريف) ولو مش موجود: /Pages من غير /Parent
  int? root;
  for (final e in objs.entries) {
    if (_pdIsType(e.value.dict, 'Catalog')) {
      final v = _pdVal(e.value.dict, '/Pages');
      if (v != null && v.startsWith('ref:')) root = int.parse(v.substring(4));
    }
  }
  if (root == null) {
    final cands = objs.entries
        .where((e) => _pdIsType(e.value.dict, 'Pages') && !e.value.dict.contains('/Parent'))
        .map((e) => e.key)
        .toList();
    if (cands.length == 1) root = cands.first;
  }
  // عدد الصفحات المكتوب في الجذر (حتى لو الشجرة نفسها مش مقروءة)
  var declared = 0;
  if (root != null && objs[root] != null) {
    final c = RegExp(r'/Count\s+(\d+)').firstMatch(objs[root]!.dict);
    if (c != null) declared = int.parse(c.group(1)!);
  }
  if (root == null || objs[root] == null) {
    // مفيش شجرة مقروءة: نعدّ كائنات /Type /Page بس
    final n = objs.values.where((o) => _pdIsType(o.dict, 'Page')).length;
    return A2RPdfPageMap(n, const [], const [], false);
  }
  final pageObjs = <int>[];
  final pageRes = <String?>[];
  final pageRot = <int>[];
  final visited = <int>{};
  bool walk(int n, String? inhRes, int inhRot, int depth) {
    if (depth > 30 || !visited.add(n)) return false;
    final o = objs![n];
    if (o == null) return false;
    final d = o.dict;
    final resV = _pdVal(d, '/Resources');
    final res = resV != null ? _pdResolveDict(objs, resV) : inhRes;
    final rv = _pdVal(d, '/Rotate');
    final rot = rv != null ? (int.tryParse(rv.split(RegExp(r'\s')).first) ?? inhRot) : inhRot;
    if (_pdIsType(d, 'Pages')) {
      final km = RegExp(r'/Kids\s*\[([^\]]*)\]').firstMatch(d);
      if (km == null) return false;
      for (final r in _pdRef.allMatches(km.group(1)!)) {
        if (!walk(int.parse(r.group(1)!), res, rot, depth + 1)) return false;
      }
      return true;
    }
    if (_pdIsType(d, 'Page')) {
      pageObjs.add(n);
      pageRes.add(res);
      pageRot.add(rot);
      return true;
    }
    return false;
  }

  var ok = false;
  try {
    ok = walk(root, null, 0, 0);
  } catch (_) {
    ok = false;
  }
  if (!ok || pageObjs.isEmpty || (declared > 0 && declared != pageObjs.length)) {
    return A2RPdfPageMap(declared > 0 ? declared : pageObjs.length, const [], const [], false);
  }
  final pages = <List<int>?>[];
  for (var i = 0; i < pageObjs.length; i++) {
    List<int>? pick;
    final res = pageRes[i];
    final xv = res != null ? _pdVal(res, '/XObject') : null;
    final xd = _pdResolveDict(objs, xv);
    if (xd != null) {
      var forms = 0;
      final imgs = <List<int>>[]; // [start, end, isJpeg]
      for (final r in _pdRef.allMatches(xd)) {
        final o = objs[int.parse(r.group(1)!)];
        if (o == null) continue;
        if (o.dict.contains('/Subtype') &&
            RegExp(r'/Subtype\s*/Form').hasMatch(o.dict)) {
          forms++;
          continue;
        }
        if (!RegExp(r'/Subtype\s*/Image').hasMatch(o.dict)) continue;
        final jpg = o.dict.contains('/DCTDecode') && _pdJpegOk(b, o.sStart, o.sEnd);
        imgs.add([o.sStart, o.sEnd, jpg ? 1 : 0]);
      }
      if (forms == 0 && imgs.isNotEmpty) {
        imgs.sort((a, b2) => (b2[1] - b2[0]).compareTo(a[1] - a[0]));
        final big = imgs.first;
        final bigLen = big[1] - big[0];
        // صورة الصفحة = أكبر صورة، والباقي لازم يكون صغير جداً (شعار/علامة مائية) علشان نعتمدها
        final othersSmall = imgs.skip(1).every((x) => (x[1] - x[0]) * 10 < bigLen);
        if (big[2] == 1 && othersSmall) pick = [big[0], big[1]];
      }
    }
    pages.add(pick);
  }
  return A2RPdfPageMap(pages.length, pages, pageRot, true);
}

/// خطة قراءة صفحات الملف للعدّ السريع والتعريف.
/// pages[i] = حدود صورة JPEG للصفحة i، أو null = الصفحة تتقرا بالتحويل (render) لأنها مش صورة JPEG واضحة أو متلفّة.
class A2RPdfPagePlan {
  final List<List<int>?> pages;
  final String? note; // ملاحظة للمستخدم (عدد الصفحات مختلف ...)
  final bool review; // الملف محتاج مراجعة (مقدرناش نتأكد من الصفحات)
  final int realPages; // 0 = مش معروف
  A2RPdfPagePlan(this.pages, this.note, this.review, this.realPages);
}

A2RPdfPagePlan a2rPdfPagePlan(Uint8List b, List<List<int>> ranges) {
  A2RPdfPageMap m;
  try {
    m = a2rPdfPageMap(b);
  } catch (_) {
    m = A2RPdfPageMap(0, const [], const [], false);
  }
  bool sameAsRanges(List<List<int>?> p) {
    if (p.length != ranges.length) return false;
    for (var i = 0; i < p.length; i++) {
      final x = p[i];
      if (x == null || x[0] != ranges[i][0] || x[1] != ranges[i][1]) return false;
    }
    return true;
  }

  // مفيش ولا صورة صفحة كبيرة (PDF رقمي أو كل الصور صغيرة): نفس الطريقة القديمة بالظبط
  if (ranges.isEmpty && !m.mapped) return A2RPdfPagePlan(const [], null, false, m.pageCount);
  if (m.mapped) {
    // صفحة متلفّة (/Rotate) أو صورتها صغيرة (≤ 20KB زي الطريقة القديمة): بتتحوّل لوحدها بدل ما تتقرا من الصورة
    final pages = <List<int>?>[
      for (var i = 0; i < m.pages.length; i++)
        (m.rotate[i] % 360 != 0 ||
                m.pages[i] == null ||
                m.pages[i]![1] - m.pages[i]![0] <= 20000)
            ? null
            : m.pages[i],
    ];
    // A parsed page tree is authoritative. Never replace null/rotated
    // pages with raw JPEG order, even when image and page counts match.
    final jpegPages = pages.where((p) => p != null).length;
    if (jpegPages == pages.length) {
      if (sameAsRanges(pages)) return A2RPdfPagePlan(pages, null, false, m.pageCount);
      final diffN = ranges.length != pages.length;
      return A2RPdfPagePlan(
        pages,
        diffN
            ? 'عدد الصفحات مختلف — راجع الملف: الملف ${pages.length} صفحة وصور الصفحات ${ranges.length} (اتقرت كل صفحة من صورتها حسب ترتيب الملف)'
            : 'ترتيب صور الصفحات جوه الملف مختلف عن ترتيب الصفحات — اتقرت بترتيب الصفحات الصح',
        diffN,
        m.pageCount,
      );
    }
    final rend = <int>[
      for (var i = 0; i < pages.length; i++)
        if (pages[i] == null) i + 1,
    ];
    final diffN = ranges.length != pages.length;
    return A2RPdfPagePlan(
      pages,
      '${diffN ? 'عدد الصفحات مختلف — راجع الملف: الملف ${pages.length} صفحة وصور الصفحات ${ranges.length} • ' : ''}'
      'الصفحات ${rend.join('، ')} اتقرت بالتحويل (صورتها مش JPEG عادية أو صغيرة أو الصفحة متلفّة)',
      diffN,
      m.pageCount,
    );
  }
  // الشجرة مش مقروءة: الطريقة القديمة، ولو عدد الصفحات معروف ومختلف نعلّم الملف للمراجعة
  final pl = ranges.map((r) => <int>[r[0], r[1]]).toList();
  if (m.pageCount > 0 && m.pageCount != ranges.length && ranges.isNotEmpty) {
    return A2RPdfPagePlan(
      pl,
      'عدد الصفحات مختلف — راجع الملف: الملف ${m.pageCount} صفحة واتقرا منه ${ranges.length} صورة',
      true,
      m.pageCount,
    );
  }
  return A2RPdfPagePlan(pl, null, false, m.pageCount);
}

// خطة صفحات الملف (في isolate علشان الواجهة ما تهنجش)
Future<A2RPdfPagePlan> _pdfPagePlanAsync(Uint8List b) =>
    Isolate.run(() => a2rPdfPagePlan(b, _pdfJpegRanges(b)));

// ───────── قراءات الصفحات المحفوظة من مرحلة التعريف: علشان نفس الصورة ما تتقراش مرتين ─────────
// المفتاح = مكان الصورة + طولها + بصمة (FNV) لكل البايتات، فبيتستخدم بس لو الصورة نفسها بالظبط.
final Map<String, RecognizedText> _ocrCache = <String, RecognizedText>{};
const int _kOcrCacheMax = 60; // حد أقصى علشان الذاكرة (صفحات التعريف بس: غالباً 1-3 صفحات لكل ملف)

String _jpegKey(Uint8List b, List<int> rg) {
  var h = 0x811c9dc5;
  for (var i = rg[0]; i < rg[1]; i++) {
    h = ((h ^ b[i]) * 0x01000193) & 0xFFFFFFFF;
  }
  return '${rg[0]}:${rg[1]}:${h.toRadixString(16)}';
}

void _ocrCachePut(String k, RecognizedText t) {
  if (_ocrCache.length < _kOcrCacheMax) _ocrCache[k] = t;
}

/// قراءة صورة JPEG لصفحة (من الذاكرة لو اتقرت قبل كده بنفس البايتات)
Future<RecognizedText> _ocrJpegPage(
  TextRecognizer rec,
  Uint8List bytes,
  List<int> rg,
  String name, {
  bool keep = false,
}) async {
  final k = _jpegKey(bytes, rg);
  final c = keep ? _ocrCache[k] : _ocrCache.remove(k);
  if (c != null) return c;
  _ensureMTmp();
  final path = '$mTmpDir/$name.jpg';
  await File(path).writeAsBytes(Uint8List.sublistView(bytes, rg[0], rg[1]));
  try {
    final res = await _ocr(rec, path);
    if (keep) _ocrCachePut(k, res);
    return res;
  } finally {
    try {
      File(path).deleteSync();
    } catch (_) {}
  }
}

/// تحويل صفحة واحدة لصورة PNG (نفس طريقة التحويل القديمة) - للصفحات اللي مش صورة JPEG
Future<String> _renderPagePng(Uint8List bytes, int pi, String path, int dpiWant) async {
  final dpi = await _safeDpi(bytes, pi, dpiWant.toDouble());
  await for (final page in Printing.raster(bytes, pages: [pi], dpi: dpi)) {
    final png = await page.toPng();
    _ensureMTmp();
    await File(path).writeAsBytes(png);
    return path;
  }
  throw Exception('render failed p${pi + 1}');
}

class _SA {
  final String t;
  final double cx, cy, l, r;
  double? v; // مبلغ الإيصال (لعلامة amount بس)
  _SA(this.t, this.cx, this.cy, this.l, this.r);
}

// مبلغ بصيغة 1,234.56 أو 12.50. بنرفض الرقم لو لازق في حرف قبله (S21.57 = غالباً 521.57 اتقرا غلط) علشان ما نحسبش مبلغ غلط
final RegExp _amtRe = RegExp(
  r'(?<![\dA-Za-z.,])(\d{1,3}(?:,\d{3})*|\d+)\.(\d{2})(?!\d)',
);
double? _amtIn(String t) {
  final m = _amtRe.firstMatch(t);
  if (m == null) return null;
  return double.tryParse('${m.group(1)!.replaceAll(',', '')}.${m.group(2)}');
}

class _StructPage {
  int sm = 0, mx = 0;
  int sm2 =
      0; // الطريقة التانية: علامات إيصال الدفع بس (من غير الشعار/Terminal)
  int sm3 = 0; // الطريقة 3 (الأساسية): عدّ بالتسلسل الرأسي للعلامات جوه كل عمود
  int vote = 0, voteN = 0; // التصويت: العدد اللي أكتر أنواع علامات متفقة عليه (voteN = كام نوع اتفق)
  double h = 3000;
  final Map<String, int> types = {};
  final List<double> amts = []; // مبالغ الإيصالات اللي اتقرت بوضوح في الصفحة
  final List<String> dbgAmt = []; // تشخيص: سطور AMOUNT اللي اتعدّت (نص@مكانها%)
}

// الطريقة 3: عدّ بالتسلسل الرأسي. كل إيصال علاماته بالترتيب من فوق لتحت: شعار ← Terminal ← RRN ← AMOUNT ← Approved.
// بنمشي على علامات العمود من فوق، وكل ما الترتيب يرجع للأول (رتبة أقل أو زي اللي قبلها) يبقى ده إيصال جديد.
// علامة ناقصة (قلم/تغطية/OCR) مش بتغيّر العدد، وعلامة زيادة قريبة جداً من نفس النوع (أقل من 0.7 من المسافة بين إيصالين) بتتدمج.
int _seqCountCol(List<_SA> col, double h) {
  const rank = <String, int>{
    'logo': 0,
    'term': 1,
    'rrn': 2,
    'amount': 3,
    'appr': 4,
  };
  final c = [...col]..sort((a, b) => a.cy.compareTo(b.cy));
  final strong = <double>[
    for (final a in c)
      if (a.t == 'logo' || a.t == 'amount' || a.t == 'appr') a.cy,
  ]..sort();
  final gaps = <double>[];
  for (var i = 1; i < strong.length; i++) {
    final g = strong[i] - strong[i - 1];
    if (g > 0.03 * h) gaps.add(g);
  }
  var pitch = 0.1 * h;
  if (gaps.isNotEmpty) {
    gaps.sort();
    final m = gaps.length ~/ 2;
    pitch = gaps.length.isOdd ? gaps[m] : (gaps[m - 1] + gaps[m]) / 2;
  }
  final minP = 0.7 * pitch;
  var n = 0, last = -1;
  final lastCy = <String, double>{};
  for (final a in c) {
    final rk = rank[a.t] ?? 0;
    if (last < 0) {
      n = 1;
    } else if (rk <= last) {
      final prev = lastCy[a.t];
      if (prev != null && a.cy - prev < minP) continue;
      n++;
    }
    last = rk;
    lastCy[a.t] = a.cy;
  }
  return n;
}

// ورقة تعريف صغيرة (اسم + وحدة + TID + تاريخ) بتكون جوه الملف: مش إيصال دفع فمتتعدّش
bool _isIdSlip(RecognizedText res) {
  final lines = toLines(res);
  if (lines.isEmpty || lines.length > 16) return false;
  final all = lines.map((l) => l.text.toUpperCase()).join('\n');
  // أي علامة من علامات إيصال الدفع = مش ورقة تعريف
  if (RegExp(
    r'TERMINAL|RRN|AMOUNT|APPROVED|NATIONAL|BANK\s*OF\s*EGYPT|BATCH|TOTAL|SALE|GRAND|CARD|REPRINT',
  ).hasMatch(all)) {
    return false;
  }
  // رقم RRN (12 رقم) معناه إيصال حقيقي
  if (RegExp(r'(?<!\d)\d{12}(?!\d)')
      .hasMatch(all.replaceAll(RegExp(r'[ \t]'), '')))
    return false;
  // TID بقراءة متساهلة (TID:50335987 أو T1D أو TlD ...)
  final hasTid =
      RegExp(r'\bT\s?[I1L|]\s?D\b\W{0,4}[\dOo]{7,9}').hasMatch(all) ||
      RegExp(r'\bT\s?[I1L|]\s?D\b').hasMatch(all);
  if (hasTid) return true;
  // لو كلمة TID اتقرت غلط: رقم ماكينة معروف + تاريخ، من غير أي علامات إيصال
  final hasDate = RegExp(r'\d{2}\s?[/.\-]\s?\d{2}\s?[/.\-]\s?20\d{2}')
      .hasMatch(all);
  return hasDate && lines.length <= 8 && findTerminalIn([all]) != null;
}

// عدّ الإيصالات بالهيكل: كل إيصال له شعار + Terminal ID + RRN + AMOUNT + Approved (مرة واحدة)
// بنجمع العلامات دي ونقسمها أعمدة، وفي كل عمود أكتر علامة متكررة = عدد الإيصالات
_StructPage _structCount(RecognizedText res) {
  final out = _StructPage();
  final lines = toLines(res);
  if (lines.isEmpty) return out;
  var h = 0.0, w = 0.0;
  for (final l in lines) {
    if (l.bottom > h) h = l.bottom;
    if (l.right > w) w = l.right;
  }
  out.h = h;
  final all = <_SA>[];
  final nameRe = RegExp(r'NATIONAL|BANK\s*OF\s*EGYPT');
  final rrnRe = RegExp(r'(?<![A-Z])R{1,2}N\W{0,3}\d');
  final amtRe = RegExp(r'^\s*AMOUNT\b');
  final amtBad = RegExp(r'FROM|ACCOUNT|CONFIRM|DEBIT|\bMY\b');
  // "AMOUNT" اللي في نص التوقيع (I AUTHORIZE TO DEBIT THE ABOVE AMOUNT...) لو OCR غلط في FROM/MY بتتعدّ إيصال وهمي.
  // AMOUNT الحقيقي بييجي قبل Approved، فلو فوقه Approved في نفس العمود ومفيش بينهم شعار/Terminal/RRN يبقى ده ذيل الإيصال.
  bool isTailAmount(OcrLine l) {
    final lcx = (l.left + l.right) / 2;
    OcrLine? ap;
    for (final o in lines) {
      if (identical(o, l)) continue;
      if (o.cy >= l.cy || l.cy - o.cy > 0.25 * h) continue;
      if (((o.left + o.right) / 2 - lcx).abs() > 0.1 * w) continue;
      if (!o.text.toUpperCase().contains('APPROVED')) continue;
      if (ap == null || o.cy > ap.cy) ap = o;
    }
    if (ap == null) return false;
    for (final o in lines) {
      if (o.cy <= ap.cy || o.cy >= l.cy) continue;
      if (((o.left + o.right) / 2 - lcx).abs() > 0.1 * w) continue;
      final t = o.text.toUpperCase();
      if (nameRe.hasMatch(t) ||
          t.contains('TERMINAL') ||
          t.contains('MERCHANT ID') ||
          rrnRe.hasMatch(t))
        return false;
    }
    return true;
  }

  for (final l in lines) {
    final u = l.text.toUpperCase();
    void add(String t, [double? v]) =>
        all.add(_SA(t, (l.left + l.right) / 2, l.cy, l.left, l.right)..v = v);
    if (nameRe.hasMatch(u)) add('logo');
    if (u.contains('TERMINAL')) add('term');
    if (rrnRe.hasMatch(u)) add('rrn');
    if (amtRe.hasMatch(u) && !amtBad.hasMatch(u) && !isTailAmount(l)) {
      // المبلغ: في نفس السطر، أو في سطر جنبه على نفس الارتفاع جوه نفس الإيصال
      var av = _amtIn(l.text);
      if (av == null) {
        OcrLine? nb;
        var nd = double.infinity;
        for (final o in lines) {
          if (identical(o, l)) continue;
          if ((o.cy - l.cy).abs() > l.h * 0.7) continue;
          final gap = o.left - l.right;
          if (gap < -l.h || gap > w * 0.2) continue;
          if (gap < nd && _amtIn(o.text) != null) {
            nd = gap;
            nb = o;
          }
        }
        if (nb != null) av = _amtIn(nb.text);
      }
      add('amount', av);
      out.dbgAmt.add(
        '${l.text.length > 22 ? l.text.substring(0, 22) : l.text}@${h > 0 ? (l.cy * 100 / h).round() : 0}%',
      );
    }
    if (u.contains('APPROVED')) add('appr');
  }
  // إزالة التكرار (نفس العلامة اتقرت مرتين)
  final ded = <_SA>[];
  for (final a in all) {
    var dup = false;
    for (final o in ded) {
      if (o.t == a.t &&
          o.l < a.r &&
          a.l < o.r &&
          (o.cy - a.cy).abs() < h * 0.02) {
        dup = true;
        break;
      }
    }
    if (!dup) ded.add(a);
  }
  for (final a in ded) {
    out.types[a.t] = (out.types[a.t] ?? 0) + 1;
    if (a.t == 'amount' && a.v != null) out.amts.add(a.v!);
  }
  if (ded.isEmpty) return out;
  out.mx = out.types.values.reduce((a, b) => a > b ? a : b);
  final freqV = <int, int>{};
  for (final v in out.types.values) {
    if (v > 0) freqV[v] = (freqV[v] ?? 0) + 1;
  }
  freqV.forEach((v, c) {
    if (c > out.voteN || (c == out.voteN && v < out.vote)) {
      out.vote = v;
      out.voteN = c;
    }
  });
  // أعمدة
  ded.sort((a, b) => a.cx.compareTo(b.cx));
  final cols = <List<_SA>>[];
  var cur = <_SA>[ded.first];
  for (var i = 1; i < ded.length; i++) {
    if (ded[i].cx - cur.last.cx > w * 0.07) {
      cols.add(cur);
      cur = <_SA>[];
    }
    cur.add(ded[i]);
  }
  cols.add(cur);
  // لكل عمود: كل علامة بتظهر مرة واحدة في كل إيصال، فأكبر عدد لأي علامة = عدد الإيصالات في العمود
  // (لو علامة اتقرت ناقصة التانية بتعوّض، ومش بيتأثر بميل الإيصال ولا بترتيب القراءة)
  // الطريقة 1 (القديمة): أكبر عدد لأي علامة (شعار/Terminal/RRN/AMOUNT/APPROVED).
  // الطريقة 2: علامات إيصال الدفع بس (rrn/amount/appr)، لأن الشعار و Terminal موجودين كمان في إيصال الإقفال فبيزوّدوا إيصال.
  // الاتنين من نفس قراءة الـ OCR (من غير أي وقت زيادة).
  var n = 0, n2 = 0, n3 = 0;
  for (final c in cols) {
    final cnt = <String, int>{};
    for (final a in c) {
      cnt[a.t] = (cnt[a.t] ?? 0) + 1;
    }
    n += cnt.values.reduce((a, b) => a > b ? a : b);
    var pay = 0;
    for (final k in const ['rrn', 'amount', 'appr']) {
      final v = cnt[k] ?? 0;
      if (v > pay) pay = v;
    }
    n2 += pay;
    n3 += _seqCountCol(c, h);
  }
  // صفحة فيها إيصال أو اتنين كبار (غالباً آخر صفحة): علامات الإيصال الواحد (الشعار / Terminal / AMOUNT)
  // بتتوزع على أعمدة غلط فالعدد بيزيد (إيصال واحد اتعدّ 4). لو 3 علامات أو أكتر اتفقوا على نفس العدد
  // الكلي للصفحة، يبقى ده العدد الصح ومفيش طريقة تعدّي فوقه.
  var strongTypes = 0;
  for (final v in out.types.values) {
    if (v == out.mx) strongTypes++;
  }
  if (strongTypes >= 3) {
    if (n > out.mx) n = out.mx;
    if (n2 > out.mx) n2 = out.mx;
    if (n3 > out.mx) n3 = out.mx;
  }
  out.sm = n;
  out.sm2 = n2;
  out.sm3 = n3;
  return out;
}

bool sameDay(ReceiptItem a, ReceiptItem b) =>
    a.date == null || b.date == null || a.date == b.date;

// بيجيب كل التطبيقات اللي تقدر تفتح فولدر (مدير ملفات) بأيقوناتها ويخلّيك تختار (وتحفظ الافتراضي لو عايز)
Future<bool> chooseAndOpenFolder(BuildContext context, String path) async {
  var handlers = <Map<String, String>>[];
  try {
    handlers = _toHandlers(
      await _chan.invokeMethod<List<dynamic>>('folderHandlers', {'path': path}),
    );
  } catch (_) {}
  handlers = handlers.where((h) => h['pkg'] != 'com.termux').toList();
  _numberVariants(handlers);
  if (!context.mounted) return false;
  final picked = await chooseHandler(
    context,
    title: 'افتح الفولدر بواسطة',
    handlers: handlers,
    prefKey: 'defFolder',
    systemOption: <String, String>{
      'pkg': '',
      'cls': '',
      'kind': 'tree',
      'label': 'متصفح ملفات النظام',
    },
  );
  if (picked == null) return true; // المستخدم قفل القايمة
  try {
    final ok = await _chan.invokeMethod<bool>('openFolderWith', {
      'path': path,
      'pkg': picked['pkg'] ?? '',
      'cls': picked['cls'] ?? '',
      'kind': picked['kind'] ?? '',
    });
    return ok == true;
  } catch (_) {
    return false;
  }
}

Map<String, String>? _loadDefaultHandler(String key) {
  try {
    final v = _readCfg()[key];
    if (v is Map)
      return {for (final e in v.entries) e.key.toString(): e.value.toString()};
  } catch (_) {}
  return null;
}

void _saveDefaultHandler(String key, Map<String, String>? h) {
  try {
    final cfg = _readCfg();
    if (h == null) {
      cfg.remove(key);
    } else {
      cfg[key] = h;
    }
    _writeCfg(cfg);
  } catch (_) {}
}

// بيمسح الاختيارات المحفوظة (المعرض / ملفات PDF) علشان تختار من جديد
void resetDefaultHandlers(BuildContext context) {
  for (final k in ['defFolder', 'defImage', 'defPdf']) {
    _saveDefaultHandler(k, null);
  }
  ScaffoldMessenger.of(context).showSnackBar(
    const SnackBar(
      content: w.Text(
        'اتمسحت التطبيقات الافتراضية. هتختار من جديد المرة الجاية.',
      ),
    ),
  );
}

List<Map<String, String>> _toHandlers(dynamic r) {
  final out = <Map<String, String>>[];
  if (r is List) {
    for (final e in r) {
      if (e is Map)
        out.add({
          for (final en in e.entries) en.key.toString(): en.value.toString(),
        });
    }
  }
  return out;
}

// لو نفس التطبيق ظهر بأكتر من طريقة فتح، بنسيب الأولى بس
void _numberVariants(List<Map<String, String>> hs) {
  final seen = <String>{};
  hs.removeWhere((h) => !seen.add(h['pkg'] ?? ''));
}

Widget _handlerTile(Widget icon, String label, VoidCallback onTap) => InkWell(
  borderRadius: BorderRadius.circular(12),
  onTap: onTap,
  child: SizedBox(
    width: 84,
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          icon,
          const SizedBox(height: 4),
          Text(
            label,
            maxLines: 2,
            textAlign: TextAlign.center,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: kFsXs),
          ),
        ],
      ),
    ),
  ),
);

// بيعرض التطبيقات المتاحة وانت تختار. لو اخترت "الافتراضي" بيتحفظ وبعدها بيفتح علطول
Future<Map<String, String>?> chooseHandler(
  BuildContext context, {
  required String title,
  required List<Map<String, String>> handlers,
  required String prefKey,
  Map<String, String>? systemOption,
}) async {
  final saved = _loadDefaultHandler(prefKey);
  if (saved != null) {
    if (systemOption != null &&
        saved['kind'] == systemOption['kind'] &&
        (saved['pkg'] ?? '').isEmpty) {
      return saved;
    }
    if (handlers.any(
      (h) =>
          h['pkg'] == saved['pkg'] &&
          h['cls'] == saved['cls'] &&
          h['kind'] == saved['kind'],
    )) {
      return saved;
    }
  }
  if (!context.mounted) return null;
  var makeDefault = false;
  return showModalBottomSheet<Map<String, String>>(
    context: context,
    isScrollControlled: true,
    builder: (c) => StatefulBuilder(
      builder: (c, setS) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              title: Text(
                title,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
            ),
            CheckboxListTile(
              value: makeDefault,
              controlAffinity: ListTileControlAffinity.leading,
              onChanged: (v) => setS(() => makeDefault = v ?? false),
              title: const Text('خليه الافتراضي (يفتح علطول المرة الجاية)'),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 4, 8, 12),
              child: Wrap(
                alignment: WrapAlignment.center,
                spacing: 6,
                runSpacing: 10,
                children: [
                  for (final h in handlers)
                    _handlerTile(
                      h['icon'] != null && h['icon']!.isNotEmpty
                          ? Image.memory(
                              base64Decode(h['icon']!),
                              width: 52,
                              height: 52,
                            )
                          : const Icon(Icons.apps, size: 52),
                      h['label'] ?? h['pkg'] ?? '',
                      () {
                        if (makeDefault) _saveDefaultHandler(prefKey, h);
                        Navigator.pop(c, h);
                      },
                    ),
                  if (systemOption != null)
                    _handlerTile(
                      const Icon(Icons.folder_special, size: 52),
                      systemOption['label'] ?? 'النظام',
                      () {
                        if (makeDefault)
                          _saveDefaultHandler(prefKey, systemOption);
                        Navigator.pop(c, systemOption);
                      },
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

// اختيار صور/ملفات من أي تطبيق معرض أو ملفات (انت اللي تختار وتحفظ الافتراضي).
// بترجع null لو الطريقة دي مش متاحة (الجزء الـ native ناقص)، ولستة فاضية لو لغيت.
Future<List<String>?> pickFilesViaChooser(
  BuildContext context, {
  required String mime,
  required String title,
  required String prefKey,
}) async {
  try {
    var handlers = _toHandlers(
      await _chan.invokeMethod<List<dynamic>>('pickHandlers', {'mime': mime}),
    );
    _numberVariants(handlers);
    if (!context.mounted) return null;
    final picked = await chooseHandler(
      context,
      title: title,
      handlers: handlers,
      prefKey: prefKey,
      systemOption: <String, String>{
        'pkg': '',
        'cls': '',
        'kind': 'system',
        'label': 'منتقي ملفات النظام',
      },
    );
    if (picked == null) return <String>[];
    final r = await _chan.invokeMethod<List<dynamic>>('pickWith', {
      'mime': mime,
      'pkg': picked['pkg'] ?? '',
      'cls': picked['cls'] ?? '',
      'kind': picked['kind'] ?? '',
    });
    if (r == null) return null;
    return [for (final e in r) e.toString()];
  } catch (e) {
    _dbg('pickFilesViaChooser error: $e');
    return null;
  }
}

// بيطلب إعفاء التطبيق من توفير البطارية علشان يفضل شغال في الخلفية (مرة واحدة، أو بالقوة من القايمة)
Future<void> askBatteryExempt({bool force = false}) async {
  try {
    final ok = await _chan.invokeMethod<bool>('batteryExempt');
    if (ok == true) return;
    final cfg = _readCfg();
    if (!force && cfg['batteryAsked'] == true) return;
    cfg['batteryAsked'] = true;
    _writeCfg(cfg);
    await _chan.invokeMethod('requestBatteryExempt');
  } catch (_) {}
}

// لو إذن الإشعارات مقفول: مفيش إشعار هيظهر وانت برا التطبيق. بنقولك وبنفتحلك الإعدادات
Future<void> ensureNotifPerm(BuildContext context) async {
  try {
    var st = await Permission.notification.status;
    if (!st.isGranted) st = await Permission.notification.request();
    if (st.isGranted) return;
  } catch (_) {
    return;
  }
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: w.Text(
        tr(
          'الإشعارات مقفولة للتطبيق، فمش هيجيلك إشعار النتيجة وانت برا التطبيق. فعّلها من الإعدادات.',
        ),
      ),
      duration: const Duration(seconds: 12),
      action: SnackBarAction(
        label: tr('الإعدادات'),
        onPressed: () {
          openAppSettings();
        },
      ),
    ),
  );
}

String _periodLabelOf(int d) => d == 0
    ? 'اليوم'
    : d == 1
    ? 'يومين'
    : d == 2
    ? '3 أيام'
    : 'الكل';

// عدّاد صغير جوه لوحة الإحصائيات: رقم + اسم. بيتضغط بس لو ليه إجراء.
Widget _statChip(
  IconData icon,
  String label,
  String value,
  MaterialColor c, {
  VoidCallback? onTap,
}) => Expanded(
  child: Builder(
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      final dim = value == '0';
      final col = dim ? cs.onSurfaceVariant.withAlpha(140) : _tone(ctx, c);
      return InkWell(
        borderRadius: BorderRadius.circular(10),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              FittedBox(
                fit: BoxFit.scaleDown,
                child: w.Text(
                  value,
                  style: TextStyle(
                    fontSize: kFsLg,
                    fontWeight: FontWeight.w800,
                    color: col,
                  ),
                ),
              ),
              const SizedBox(height: 2),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(icon, size: 12, color: col),
                  const SizedBox(width: 3),
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        label,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: kFsXs,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    },
  ),
);

// لوحة الإحصائيات الموحّدة: رقم رئيسي كبير فوق، وعدّادات ثانوية تحته في صف واحد
Widget _statHero(
  BuildContext context,
  IconData icon,
  String label,
  String value,
  List<Widget> chips,
) {
  final cs = Theme.of(context).colorScheme;
  final kids = <Widget>[];
  for (var i = 0; i < chips.length; i++) {
    if (i > 0)
      kids.add(Container(width: 1, height: 30, color: cs.outlineVariant));
    kids.add(chips[i]);
  }
  return Container(
    padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
    decoration: BoxDecoration(
      color: cs.surfaceContainerLow,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: cs.outlineVariant),
    ),
    child: Column(
      children: [
        Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: cs.primary.withAlpha(34),
                borderRadius: BorderRadius.circular(11),
              ),
              child: Icon(icon, size: 21, color: cs.primary),
            ),
            const SizedBox(width: 10),
            Text(
              label,
              style: TextStyle(fontSize: kFsMd, color: cs.onSurfaceVariant),
            ),
            Expanded(
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: w.Text(
                    value,
                    textDirection: TextDirection.ltr,
                    style: const TextStyle(
                      fontSize: kFsXl,
                      fontWeight: FontWeight.w800,
                      height: 1.1,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Divider(height: 1, color: cs.outlineVariant),
        const SizedBox(height: 2),
        Row(children: kids),
      ],
    ),
  );
}

// كارت إحصائية: الرقم هو الأبرز، الاسم تحته. بيتلوّن بحدود خفيفة لما الرقم مش صفر. بيتضغط بس لو ليه إجراء.
Widget _statCard(
  IconData icon,
  String label,
  String value,
  Color c, {
  VoidCallback? onTap,
  bool compact = false,
}) => Expanded(
  child: Builder(
    builder: (ctx) {
      final dim = value == '0';
      final cs = Theme.of(ctx).colorScheme;
      final accent = c == Colors.blueGrey ? cs.primary : c;
      final active = !dim && c != Colors.blueGrey;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Material(
          color: active
              ? accent.withAlpha(_isDark(ctx) ? 34 : 26)
              : cs.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(
              color: active ? accent.withAlpha(120) : cs.outlineVariant,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: SizedBox(
              height: 58,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: w.Text(
                        value,
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          fontSize: kFsLg,
                          height: 1.15,
                          color: dim
                              ? cs.onSurfaceVariant.withAlpha(150)
                              : cs.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          icon,
                          size: 11,
                          color: dim
                              ? cs.onSurfaceVariant.withAlpha(120)
                              : accent,
                        ),
                        const SizedBox(width: 3),
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              label,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: kFsXs,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  ),
);

// فلتر مضغوط (شيبس صغيرة على نفس سطر "عرض"). شيب المراجعة رمادي لو مفيش مراجعة
Widget _filterRowCompact(
  bool reviewOnly,
  int all,
  int review,
  void Function(bool) onPick,
) {
  const tight = VisualDensity(horizontal: -3, vertical: -3);
  const fs = TextStyle(fontSize: kFsSm);
  return Row(
    children: [
      const Icon(Icons.filter_list_rounded, size: 16),
      const SizedBox(width: 6),
      const Text(
        'عرض',
        style: TextStyle(fontWeight: FontWeight.bold, fontSize: kFsSm),
      ),
      const SizedBox(width: 8),
      ChoiceChip(
        label: Text('الكل ($all)', style: fs),
        visualDensity: tight,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        selected: !reviewOnly,
        onSelected: (_) => onPick(false),
      ),
      const SizedBox(width: 6),
      ChoiceChip(
        label: Text('مراجعة ($review)', style: fs),
        visualDensity: tight,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        selected: reviewOnly,
        onSelected: review == 0 ? null : (_) => onPick(true),
      ),
    ],
  );
}

// لون ثابت لكل وحدة (حسب رقم الصف) علشان تتميز بالنظر
Color _unitColor(int? row) {
  const p = [
    kInfo,
    Colors.teal,
    Colors.purple,
    Colors.orange,
    Colors.pink,
    Colors.indigo,
    kOk,
    Colors.brown,
    Colors.cyan,
    kErr,
    Colors.lime,
    Colors.deepPurple,
  ];
  if (row == null) return Colors.grey;
  return p[row % p.length];
}

// ───────────────────── الشاشة الرئيسية ─────────────────────
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  AppLifecycleState _life = AppLifecycleState.resumed;
  int days = 0;
  String? customDir;
  String? customOut;
  bool busy = false;
  double progress = 0;
  String status = 'اضغط "فحص التقفيل" لسحب الصور وتوليد الإكسيل والـ PDF.';
  final List<ReceiptItem> processedItems = [];
  final List<SysTotal> sysReads = []; // صور السيستم اللي اتقرت
  String? standardXlsxPath;
  String? generatedPdfPath;
  List<String> extraPdfPaths = [];
  List<int> missingTerminals = [];
  final List<String> warnings = [];
  final List<String> excludedPay = [];
  bool autoRotate = false; // أبطأ: بيجرّب تدوير كل صورة مش إيصال
  String sourceNote = '';
  bool reviewOnly = false;
  bool sysOnly = false;
  // v115: صور السيستم بقت وش التاني لنفس صفحة التقفيل (قلب كارت) بدل صفحة منفصلة
  bool sysFlip = false;
  String _sysQ = '';
  int _sysSort = 1;
  bool _sysReviewOnly = false;
  final TextEditingController _sysSearchCtl = TextEditingController();
  String _q = '';
  int _sort = 0;
  final TextEditingController _searchCtl = TextEditingController();
  bool stopReq = false;
  bool autoScan = false;
  bool settingsOpen = false;
  Timer? _autoTimer;
  Set<String> _quickPend =
      <String>{}; // ملفات جديدة لسه حجمها بيتغير (التنزيل ما خلصش)
  bool _fullRunning = false; // فحص يدوي كامل شغال أو بيبدأ: الفحص الخفيف يستنى
  bool reviewHold =
      false; // الإكسيل/الـ PDF متوقفين لحد ما تخلّص مراجعة الإيصالات

  void _saveClosing({bool force = false}) {
    if (busy && !force) return;
    saveClosingState(
      items: processedItems,
      sys: sysReads,
      missing: missingTerminals,
      warnings: warnings,
      excludedPay: excludedPay,
      sourceNote: sourceNote,
    );
  }

  // رجوع نتايج آخر فحص بعد فتح التطبيق من جديد (الصور اللي اتمسحت من الجهاز بتتشال)
  void _restoreClosing() {
    try {
      if (processedItems.isNotEmpty || sysReads.isNotEmpty) return;
      final m = loadClosingState();
      if (m == null) return;
      final its = <ReceiptItem>[];
      for (final e in (m['items'] as List? ?? const [])) {
        if (e is! Map) continue;
        final it = ReceiptItem.fromJson(e);
        if (it.path.isEmpty || !File(it.path).existsSync()) continue;
        applyReceiptFix(it, loadFixes(), it.key);
        its.add(it);
      }
      final sys = <SysTotal>[
        for (final e in (m['sys'] as List? ?? const []))
          if (e is Map) SysTotal.fromJson(e),
      ];
      for (final s in sys) {
        applySysFix(s);
      }
      if (its.isEmpty && sys.isEmpty) return;
      processedItems.addAll(its);
      sysReads.addAll(sys);
      missingTerminals = [
        for (final e in (m['missing'] as List? ?? const [])) (e as num).toInt(),
      ];
      warnings.addAll([
        for (final e in (m['warnings'] as List? ?? const [])) e.toString(),
      ]);
      excludedPay.addAll([
        for (final e in (m['excludedPay'] as List? ?? const [])) e.toString(),
      ]);
      sourceNote = (m['sourceNote'] as String?) ?? '';
      reviewHold =
          (kHoldExcelUntilReviewed || kHoldPdfUntilReviewed) &&
          its.any((e) => e.needsReview);
      status =
          'رجّعت نتايج آخر فحص: ${_countLine()}'
          '${reviewHold ? '\n⏸️ الإكسيل والـ PDF هيتعملوا أول ما تخلّص مراجعة الإيصالات اللي عليها علامة ⚠️.' : ''}';
    } catch (_) {}
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // v97: الفحص التلقائي بيفضل على آخر حالة انت سبته عليها: لو كان شغال بيرجع يشتغل لوحده أول ما التطبيق يفتح،
    // وما بيتقفلش غير لما تقفله انت بإيدك (أو "رجّع كل الإعدادات للافتراضي").
    final cfg0 = _readCfg();
    autoScan = cfg0['autoScan'] == true;
    homeAutoG = autoScan;
    homeRunG = () => runFullPipeline();
    homeSumG = _countLine;
    openReqG.addListener(_onOpenReqHome);
    stopKeepAliveSafe();
    days = sharedDays.value;
    sharedDays.addListener(_syncDays);
    wipeSignal.addListener(_onWipe);
    settingsResetSignal.addListener(_onSettingsReset);
    customDir = loadFolder();
    customOut = loadOutDir();
    if (customOut != null && customOut!.isNotEmpty) outputDir = customOut!;
    _restoreClosing();
    if (autoScan) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _resumeAuto());
    }
  }

  // v97: رجوع الفحص التلقائي بعد فتح التطبيق من غير ما نسأل عن أي إذن تاني.
  // لو إذن اتشال: الفحص يفضل مفعّل، وبنقولك إيه الناقص بدل ما يقف من غير ما تعرف.
  Future<void> _resumeAuto() async {
    if (!mounted || !autoScan) return;
    final miss = await autoPermMissing();
    if (!mounted || !autoScan) return;
    _startAuto();
    if (miss.isNotEmpty && !busy) {
      setState(
        () => status =
            '⚠️ الفحص التلقائي لسه مفعّل، بس ناقصه: ${miss.join(' و ')}. افتحه من إعدادات التليفون علشان يشتغل صح.',
      );
    }
  }

  void _syncDays() {
    if (!mounted || busy || days == sharedDays.value) return;
    setState(() => days = sharedDays.value);
  }

  // "رجّع كل الإعدادات للافتراضي": الفولدرات والفترة والفحص التلقائي والصور المقلوبة
  void _onSettingsReset() {
    if (!mounted) return;
    if (autoScan) _setAuto(false);
    setState(() {
      customDir = null;
      customOut = null;
      outputDir = defaultOutputDir;
      autoRotate = false;
      days = 0;
    });
  }

  void _onWipe() {
    if (!mounted) return;
    setState(() {
      processedItems.clear();
      sysReads.clear();
      missingTerminals = [];
      warnings.clear();
      excludedPay.clear();
      standardXlsxPath = null;
      generatedPdfPath = null;
      extraPdfPaths = [];
      reviewOnly = false;
      reviewHold = false;
      sourceNote = '';
      deleteClosingState();
      status = 'تم مسح كل حاجة. اضغط "فحص التقفيل" لبدء يوم جديد.';
    });
  }

  // أثناء الفحص: نحدّث الشاشة بس (الملفات بتتبني في آخر المعالجة). بعد الفحص: إعادة بناء الإكسيل والـ PDF
  Future<void> _refresh() async {
    if (busy) {
      if (mounted) setState(() {});
    } else {
      await rebuildFiles();
    }
  }

  Future<void> _onSwipe(ReceiptItem it, bool approve) async {
    if (approve) {
      if (it.dupSuspect) {
        keepAsExtraBatch(it, processedItems);
        await _refresh();
      } else if (it.dateOdd) {
        it.dateFix = it.date;
        it.dateOdd = false;
        saveFix(it);
        await _refresh();
      } else {
        if (it.amount <= 0 || it.row == null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: w.Text(
                _l(
                  context,
                  'كمّل المبلغ والماكينة من زر القلم الأول.',
                  'Fill in the amount and machine with the pencil button first.',
                ),
              ),
            ),
          );
          return;
        }
        it.ok = true;
        it.alt = null;
        it.unusual = null;
        it.userExcluded = false;
        it.ignoredDoc = false;
        it.reprintSummary = false;
        it.missingBatchClosed = false;
        if (it.how != 'extra-batch') it.how = 'manual';
        saveFix(it);
        await _refresh();
      }
    } else {
      if (it.dupSuspect) {
        it.dupSuspect = false;
        it.userExcluded = true;
        it.dupDecision = 'drop';
        saveFix(it);
        await _refresh();
      } else if (it.dateOdd) {
        if (it.dateMain != null) it.date = it.dateMain;
        it.dateFix = it.date;
        it.dateOdd = false;
        saveFix(it);
        await _refresh();
      } else {
        it.userExcluded = true;
        it.ok = false;
        if (it.ignoredDoc) {
          // سحب صورة متجاهلة لـ "غلط" = تجاهلها نهائي (علشان ما تفضلش مانعة الإكسيل)
          it.ignoredDoc = false;
          it.ign = 'drop';
        }
        saveFix(it);
        await _refresh();
      }
    }
  }

  // سحب إيصال المراجعة: صح ✓ / غلط ✗ (غلط = استبعاد لو مكرر، وإلا بيفتح التصحيح)
  Widget _swipeWrap(ReceiptItem item, Widget card) {
    final okLabel = item.dupSuspect
        ? _l(context, 'احتسبه باتش ✓', 'Count it ✓')
        : (item.dateOdd
              ? _l(context, 'سيب تاريخه ✓', 'Keep date ✓')
              : _l(context, 'صح ✓', 'OK ✓'));
    final badLabel = item.dupSuspect
        ? _l(context, 'مكرر - استبعده ✗', 'Duplicate ✗')
        : (item.dateOdd
              ? _l(context, 'تاريخ الأغلب ✗', 'Use main date ✗')
              : _l(context, 'غلط (استبعاد) ✗', 'Wrong (Exclude) ✗'));
    return Dismissible(
      key: ValueKey('sw_${item.path}_${item.userExcluded}_${item.ok}'),
      direction: DismissDirection.horizontal,
      confirmDismiss: (dir) async {
        HapticFeedback.lightImpact();
        await _onSwipe(item, dir == DismissDirection.startToEnd);
        return false;
      },
      background: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        color: _tintBg(context, kOk, strong: true),
        alignment: AlignmentDirectional.centerStart,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: w.Text(
          okLabel,
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
      ),
      secondaryBackground: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        color: _tintBg(context, kErr, strong: true),
        alignment: AlignmentDirectional.centerEnd,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: w.Text(
          badLabel,
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
      ),
      child: card,
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _life = state;
    // التطبيق رايح للخلفية / بيتقفل: نحفظ نتايج التقفيل الحالية
    if (state != AppLifecycleState.resumed) _saveClosing();
    // رجعت للتطبيق: نعرض هل المراقبة كانت شغالة وانت برا (تشخيص)
    if (state == AppLifecycleState.resumed &&
        autoScan &&
        !busy &&
        _lastTickAt != null &&
        mounted) {
      final ago = DateTime.now().difference(_lastTickAt!).inSeconds;
      setState(
        () => status = ago <= 30
            ? 'المراقبة شغالة ✓ (آخر مرور على المجلد من $ago ثانية).'
            : '⚠️ المراقبة كانت واقفة وانت برا التطبيق (آخر مرور من ${ago ~/ 60} دقيقة). النظام وقّف التطبيق في الخلفية.',
      );
    }
  }

  @override
  void dispose() {
    _sysSearchCtl.dispose();
    _autoTimer?.cancel();
    _dirBounceH?.cancel();
    homeDirChangedG = null;
    try {
      _chan.invokeMethod('stopWatchDirs', {'tag': 'home'});
    } catch (_) {}
    homeRunG = null;
    homeSumG = null;
    homeAutoG = false;
    openReqG.removeListener(_onOpenReqHome);
    sharedDays.removeListener(_syncDays);
    wipeSignal.removeListener(_onWipe);
    settingsResetSignal.removeListener(_onSettingsReset);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  void _onOpenReqHome() {
    final key = openKeyOf(openReqG.value, 'home|');
    if (key != null) _openByKeyHome(key, 0);
  }

  // بيفتح شاشة تعديل الإيصال أو صورة السيستم اللي جه عنها الإشعار (لو الفحص لسه شغال بيستنى يخلص)
  Future<void> _openByKeyHome(String key, int tries) async {
    if (!mounted) return;
    if (key.startsWith('sys:')) {
      final f = key.substring(4);
      SysTotal? sy;
      for (final s in sysReads) {
        if (s.file == f) {
          sy = s;
          break;
        }
      }
      if (sy == null || busy) {
        if (tries < 15) {
          await Future.delayed(const Duration(milliseconds: 600));
          return _openByKeyHome(key, tries + 1);
        }
        return;
      }
      await editSysTotal(sy);
      return;
    }
    ReceiptItem? it;
    for (final e in processedItems) {
      if (e.key == key) {
        it = e;
        break;
      }
    }
    if (it == null || busy) {
      if (tries < 15) {
        await Future.delayed(const Duration(milliseconds: 600));
        return _openByKeyHome(key, tries + 1);
      }
      return;
    }
    await editReceipt(it);
  }

  // ───── فحص تلقائي خفيف: بيفحص الملف الجديد بس وبيبعتلك إشعار بالنتيجة (من غير ما تفتح التطبيق) ─────
  // صور الفترة المحددة اللي لسه ما اتفحصتش (مفتاح كل ملف "الاسم:الحجم")، مرتبة بوقت التعديل
  Map<String, File> _quickCandidates() {
    final dirs = customDir != null
        ? [Directory(customDir!)]
        : findWhatsAppImageDirs();
    final now = DateTime.now();
    final cutoff = days < 0
        ? DateTime(2000)
        : DateTime(now.year, now.month, now.day).subtract(Duration(days: days));
    final have = loadQuickSeen();
    final found = <File>[];
    final keyOf = <String, String>{};
    for (final d in dirs) {
      try {
        for (final e in d.listSync().whereType<File>()) {
          final lower = e.path.toLowerCase();
          if (!(lower.endsWith('.jpg') ||
              lower.endsWith('.jpeg') ||
              lower.endsWith('.png') ||
              lower.endsWith('.webp'))) {
            continue;
          }
          final b = baseName(e.path);
          if (b.startsWith('.') || b.startsWith('dup_')) continue;
          if (fileDate(e).isBefore(cutoff)) continue;
          final k = quickKeyOf(e);
          if (k.endsWith(':0') || have.contains(k)) continue;
          keyOf[e.path] = k;
          found.add(e);
        }
      } catch (_) {}
    }
    found.sort((x, y) {
      try {
        return x.lastModifiedSync().compareTo(y.lastModifiedSync());
      } catch (_) {
        return 0;
      }
    });
    final out = <String, File>{};
    for (final f in found) {
      out[keyOf[f.path]!] = f;
    }
    return out;
  }

  // أول تشغيل: الملفات الموجودة دلوقتي تعتبر اتفحصت (baseline)، والإشعارات للجديد بس
  void _quickEnsureBaseline() {
    if (quickHasBaseline()) return;
    final keys = <String>[];
    try {
      keys.addAll(_quickCandidates().keys);
    } catch (_) {}
    quickMarkSeen(keys);
  }

  Future<void> _watchService(bool on) async {
    try {
      if (on) {
        await _chan.invokeMethod('startKeepAlive', {
          'title': 'A2R POS',
          'text': 'مراقبة الإيصالات الجديدة...',
        });
      } else {
        await stopKeepAliveSafe();
      }
    } catch (_) {}
  }

  Timer? _dirBounceH;

  void _onNativeDirChangeH() {
    if (!mounted || !autoScan) return;
    _lastDirSig = '';
    _autoTick();
    _dirBounceH?.cancel();
    _dirBounceH = Timer(const Duration(milliseconds: 1600), () {
      _lastDirSig = '';
      _autoTick();
    });
  }

  void _startAuto() {
    _autoTimer?.cancel();
    _dirBounceH?.cancel();
    _quickPend = <String>{};
    _quickEnsureBaseline();
    homeDirChangedG = _onNativeDirChangeH;
    final dirs = customDir != null
        ? [customDir!]
        : findWhatsAppImageDirs().map((d) => d.path).toList();
    try {
      _chan.invokeMethod('watchDirs', {'tag': 'home', 'dirs': dirs});
    } catch (_) {}
    // مؤقت احتياطي كل 15 ثانية (المراقبة اللحظية عبر FileObserver في أندرويد)
    _autoTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _autoTick(),
    );
    _watchService(true);
  }

  void _stopAuto() {
    _autoTimer?.cancel();
    _autoTimer = null;
    _dirBounceH?.cancel();
    _dirBounceH = null;
    homeDirChangedG = null;
    try {
      _chan.invokeMethod('stopWatchDirs', {'tag': 'home'});
    } catch (_) {}
    _watchService(false);
  }

  DateTime? _lastTickAt; // آخر مرة المراقبة اشتغلت (لتشخيص: هل كانت شغالة وانت برا التطبيق؟)
  String _lastDirSig = '';
  int _idleTicks = 0;

  // توقيع خفيف للمجلدات (وقت تعديل المجلد نفسه): لو ما اتغيرش مفيش داعي نلف على آلاف الملفات
  String _dirSig() {
    try {
      final dirs = customDir != null
          ? [Directory(customDir!)]
          : findWhatsAppImageDirs();
      return dirs
          .map(
            (d) => '${d.path}:${d.statSync().modified.millisecondsSinceEpoch}',
          )
          .join('|');
    } catch (_) {
      return '';
    }
  }

  Future<void> _autoTick() async {
    _lastTickAt = DateTime.now();
    if (!mounted ||
        !autoScan ||
        busy ||
        _fullRunning ||
        chainRunning ||
        machBusyG ||
        quickBusyG)
      return;
    final ds = _dirSig();
    if (ds.isNotEmpty &&
        ds == _lastDirSig &&
        _quickPend.isEmpty &&
        ++_idleTicks < 15)
      return; // فحص كامل كل 30 ثانية على الأقل
    _idleTicks = 0;
    _lastDirSig = ds;
    if (!quickHasBaseline()) {
      _quickEnsureBaseline();
      return;
    }
    final Map<String, File> cur;
    try {
      cur = _quickCandidates();
    } catch (_) {
      return;
    }
    // الملف جاهز لما مفتاحه (الاسم:الحجم) يتكرر في دورتين ورا بعض = التنزيل خلص
    final ready = cur.entries.where((e) => _quickPend.contains(e.key)).toList();
    _quickPend = cur.keys.toSet();
    if (ready.isEmpty) return;
    if (ready.length > _kQuickBulk) {
      quickMarkSeen(ready.map((e) => e.key));
      _quickPend.removeAll(ready.map((e) => e.key));
      await _quickNotify([
        '⚠️ ظهر ${ready.length} ملف مرة واحدة (غالباً الفترة أو الفولدر اتغيّر) - ما فحصتهمش تلقائي، افحصهم بإيدك',
      ]);
      return;
    }
    await _liteScan(ready);
  }

  // الفحص الخفيف = نفس فحص التقفيل بالظبط (نفس القراءة والتكرار والترقيم والتسمية والمراجعة)
  // من غير بناء الإكسيل والـ PDF. الصور القديمة بتتاخد من الكاش فمبتتقراش تاني، فالمستهلك بس الصور الجديدة.
  Future<void> _liteScan(List<MapEntry<String, File>> ready) async {
    if (quickBusyG) return;
    quickBusyG = true;
    final lines = <String>[];
    final badKeys = <String>[]; // v101: الكروت اللي عليها ⚠️ في الإشعار ده
    String? openKey;
    var openBad = false;
    var doneLines = <String>[]; // v110: ماكينات اكتمل لها الباتش + السيستم
    try {
      final keys = ready.map((e) => e.key).toSet();
      quickNewInRunG = <String, String>{};
      await runFullPipeline(auto: true, lite: true);
      quickMarkSeen(keys);
      if (!mounted) return;
      // v107: الصورة التانية اللي نزلت مع الأولى اتقرت في نفس الفحص واتعلّمت «اتفحصت»،
      // فلازم سطرها يتبعت في نفس الإشعار (قبل كده كانت بتتقرا من غير إشعار وكأنها ما اتفحصتش)
      final extra = quickExtraArrivals(quickNewInRunG, keys, (p) => quickKeyOf(File(p)));
      if (extra.length <= _kQuickBulk) {
        for (final e in extra) {
          keys.add(e.key);
          ready = [...ready, MapEntry(e.key, File(e.value))];
        }
      }
      _dbg('LITE ready=${keys.length} extra=${extra.length}');
      for (final en in ready) {
        final name = baseName(en.value.path);
        if (warnings.any((x) => x.startsWith('$name: فشلت القراءة'))) {
          lines.add('⚠️ فشل الفحص التلقائي ($name) - افحصه بإيدك');
        }
      }
      for (final it in processedItems) {
        if (!keys.contains(it.key)) continue;
        final l = _liteLine(it);
        if (l != null) {
          lines.add(l);
          final isBad = l.startsWith('⚠️');
          if (isBad) badKeys.add(it.key);
          if (openKey == null || (isBad && !openBad)) {
            openKey = it.key;
            openBad = isBad;
          }
        }
      }
      // صور السيستم الجديدة (A2R Operations Console): مش باتش فمش في processedItems، فبنعمل لها سطر إشعار لوحدها
      final newNames = ready.map((e) => baseName(e.value.path)).toSet();
      for (final sy in sysReads) {
        if (!newNames.contains(sy.file)) continue;
        final line = _sysLiteLine(sy);
        lines.add(line);
        final isBad = line.startsWith('⚠️');
        if (isBad) badKeys.add('sys:${sy.file}');
        if (openKey == null || (isBad && !openBad)) {
          openKey = 'sys:${sy.file}';
          openBad = isBad;
        }
      }
      // v110: الماكينات اللي وصلها حاجة جديدة في الفحص ده، لو بقى عندها باتش + سيستم = إشعار «تمام» على طول
      try {
        final affected = <int>{
          for (final it in processedItems)
            if (keys.contains(it.key) && it.orderNum != null) it.orderNum!,
          for (final sy in sysReads)
            if (newNames.contains(sy.file) &&
                sy.tid != null &&
                terminals[sy.tid] != null)
              terminals[sy.tid]!.orderNum,
        };
        if (affected.isNotEmpty) doneLines = await _doneLinesFor(affected);
      } catch (e) {
        _dbg('DONE_FAIL $e');
      }
    } catch (e) {
      _dbg('LITE_FAIL $e');
    } finally {
      quickBusyG = false;
    }
    // سطر «فشل الفحص» مالوش كارت يتوافق عليه: التنبيه ده بيفضل لحد ما تفتح السجل
    final failLine = lines.any((l) => l.startsWith('⚠️ فشل الفحص'));
    if (lines.isNotEmpty || doneLines.isNotEmpty) {
      // v110: سطر الاكتمال الأول، وعنوان الإشعار نفسه «✅ أبيس 1 تمام» / «⚠️ أبيس 1: عجز ...»
      final all = <String>[
        for (final d in doneLines)
          d.startsWith('✅') ? '$d (الباتش مطابق للسيستم)' : d,
        ...lines,
      ];
      await _quickNotify(
        all,
        openKey: openKey,
        badKeys: failLine ? const <String>[] : badKeys,
        title: doneLines.isEmpty
            ? null
            : (doneLines.length == 1
                  ? doneLines.first
                  : '${doneLines.any((d) => d.startsWith('⚠️')) ? '⚠️' : '✅'} اكتمل ${doneLines.length} ماكينات'),
      );
    }
    // v107: أي ملف وصل والفحص شغال (المراقبة كانت بتتجاهله) يتشاف على طول بدل ما يستنى 15-30 ثانية
    if (mounted && autoScan) _onNativeDirChangeH();
  }

  // ── v110: بيانات كل ماكينة في يوم التقفيل (الباتشات + السيستم) ──
  String? _closingDay() {
    final dc = <String, int>{};
    for (final r in processedItems) {
      if (r.date != null) dc[r.date!] = (dc[r.date!] ?? 0) + 1;
    }
    if (dc.isEmpty) return null;
    return dc.entries.reduce((a, b) => a.value > b.value ? a : b).key;
  }

  List<MachineDayIn> _machineDayInputs({Set<int>? only}) {
    final day = _closingDay();
    bool sameDay(String? d) => d == null || day == null || d == day;
    final batch = <int, double>{};
    for (final x in processedItems) {
      if (x.counts && x.amount > 0 && x.orderNum != null && sameDay(x.date)) {
        batch[x.orderNum!] = (batch[x.orderNum!] ?? 0) + x.amount;
      }
    }
    final sys = <int, SysTotal>{};
    for (final s in sysReads) {
      final info = s.tid != null ? terminals[s.tid] : null;
      if (info == null || !sameDay(s.date)) continue;
      final cur = sys[info.orderNum];
      if (cur == null || s.printed.compareTo(cur.printed) > 0) {
        sys[info.orderNum] = s;
      }
    }
    final out = <MachineDayIn>[];
    final orders = {...batch.keys, ...sys.keys}.toList()..sort();
    for (final o in orders) {
      if (only != null && !only.contains(o)) continue;
      final tid = numToTid[o];
      final info = tid != null ? terminals[tid] : null;
      if (info == null) continue;
      out.add(
        MachineDayIn(
          orderNum: o,
          row: info.excelRow,
          label: machineLabel(o, info.unitName),
          batch: round2(batch[o] ?? 0),
          hasBatch: batch.containsKey(o),
          hasSys: sys.containsKey(o),
          sysAmount: sys[o]?.amount,
        ),
      );
    }
    return out;
  }

  // مرة واحدة لكل ماكينة في اليوم (بتتبعت تاني بس لو النتيجة اتغيرت)
  Future<List<String>> _doneLinesFor(Set<int> affected) async {
    final cur = <int, String>{};
    for (final m in _machineDayInputs(only: affected)) {
      final l = machineDoneLine(m);
      if (l != null) cur[m.orderNum] = l;
    }
    if (cur.isEmpty) return const <String>[];
    final p = await SharedPreferences.getInstance();
    Map<String, dynamic> memo;
    try {
      memo = Map<String, dynamic>.from(
        jsonDecode(p.getString('doneNotifV110') ?? '{}') as Map,
      );
    } catch (_) {
      memo = <String, dynamic>{};
    }
    final n = DateTime.now();
    final day =
        '${n.year}-${n.month.toString().padLeft(2, '0')}-${n.day.toString().padLeft(2, '0')}';
    final out = doneLinesToSend(memo, day, cur);
    await p.setString('doneNotifV110', jsonEncode(memo));
    return out;
  }

  // ── v110b: كل ماكينة من جدول الماكينات + بيانات يومها (للتقرير على شيت الماكينات) ──
  List<MachineRef> _machineRefs() {
    final days = {for (final m in _machineDayInputs()) m.orderNum: m};
    final byRow = <int, List<TerminalInfo>>{};
    for (final t in terminals.values) {
      byRow.putIfAbsent(t.excelRow, () => <TerminalInfo>[]).add(t);
    }
    final out = <MachineRef>[];
    for (final list in byRow.values) {
      list.sort((a, b) => a.orderNum.compareTo(b.orderNum));
      final mains = list.where((t) => !t.spare).toList();
      for (final t in list) {
        final k = t.spare ? null : mains.indexOf(t) + 1;
        final unit = t.unitName.trim();
        out.add(
          MachineRef(
            unitName: unit,
            k: k,
            mainCount: mains.length,
            label: t.spare
                ? machineLabel(t.orderNum, t.unitName)
                : (mains.length > 1 ? '$unit $k' : unit),
            day: days[t.orderNum],
          ),
        );
      }
    }
    return out;
  }

  // شيت الماكينات بيتختار مرة واحدة ويتحفظ في فولدر A2R@POS باسم «تقرير الماكينات.xlsx»
  Future<bool> _importMachineSheet() async {
    final paths = await pickFilesViaChooser(
      context,
      mime: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      title: 'اختار شيت الماكينات',
      prefKey: 'defXlsx',
    );
    if (paths == null || paths.isEmpty) return false;
    try {
      final b = File(paths.first).readAsBytesSync();
      buildMachineSheetXlsx(b, const <MachineRef>[]); // اتأكد إنه شيت ينفع (فيه عمود visa)
      final f = File('$baseDir/$kMachineSheetName');
      f.createSync(recursive: true);
      f.writeAsBytesSync(b);
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: w.Text('⚠️ الشيت ده مش نافع: $e')),
        );
      }
      return false;
    }
  }

  // ── v110/v110b: «📊 تقرير آخر اليوم»: شيت الماكينات (visa لكل ماكينة) + السيستم + زيادة/عجز + صفحة «زيادة وعجز» ──
  Future<void> makeDayDiffReport() async {
    void snack(String t) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: w.Text(t)));
    }

    if (processedItems.isEmpty && sysReads.isEmpty) {
      snack('مفيش إيصالات. شغّل فحص التقفيل الأول.');
      return;
    }
    var tplFile = File('$baseDir/$kMachineSheetName');
    // لو الشيت مش في الفولدر: ناخده من الشيت المرفوع على GitHub (machines.xlsx) لو موجود جوه التطبيق
    if (!tplFile.existsSync()) {
      try {
        final d = await rootBundle.load('assets/machines.xlsx');
        tplFile.createSync(recursive: true);
        tplFile.writeAsBytesSync(d.buffer.asUint8List());
      } catch (_) {}
      if (!mounted) return;
    }
    if (!tplFile.existsSync()) {
      final go = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const w.Text('شيت الماكينات'),
          content: const w.Text(
            'اختار شيت الماكينات (الإكسيل اللي فيه كل ماكينة في صف) مرة واحدة بس، '
            'وهيتحفظ في فولدر A2R@POS باسم «تقرير الماكينات.xlsx».',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const w.Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const w.Text('اختار الشيت'),
            ),
          ],
        ),
      );
      if (go != true || !mounted) return;
      if (!await _importMachineSheet()) return;
      tplFile = File('$baseDir/$kMachineSheetName');
      if (!tplFile.existsSync()) return;
    }
    final day = _closingDay() ?? 'اليوم';
    String path;
    MachineSheetResult res;
    try {
      res = buildMachineSheetXlsx(tplFile.readAsBytesSync(), _machineRefs());
      final f = File('$outputDir/الاسكندريه زيادة وعجز $day.xlsx');
      f.createSync(recursive: true);
      f.writeAsBytesSync(res.bytes);
      path = f.path;
    } catch (e) {
      snack('⚠️ فشل عمل التقرير: $e');
      return;
    }
    if (!mounted) return;
    final rv = processedItems.where((e) => e.needsReview).length;
    final act = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const w.Text('📊 تقرير آخر اليوم'),
        content: SingleChildScrollView(
          child: w.Text(
            'اتعمل: ${baseName(path)}\n'
            '• زيادة: ${res.plus} وحدة • عجز: ${res.minus} وحدة'
            '${res.missing > 0 ? '\n• ${res.missing} ماكينة ناقصها صورة (مكتوبة في التقرير)' : ''}'
            '${res.notInSheet.isNotEmpty ? '\n• مش في الشيت (في صفحة «زيادة وعجز»): ${res.notInSheet.map((m) => m.label).join('، ')}' : ''}'
            '${res.unmatchedRows.isNotEmpty ? '\n⚠️ صفوف في الشيت ملهاش ماكينة: ${res.unmatchedRows.join('، ')}' : ''}'
            '${rv > 0 ? '\n⚠️ لسه $rv إيصال محتاج مراجعة، الأرقام ممكن تتغير' : ''}',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'sheet'),
            child: const w.Text('تغيير الشيت'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'share'),
            child: const w.Text('مشاركة'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, 'open'),
            child: const w.Text('فتح'),
          ),
        ],
      ),
    );
    if (act == 'open') {
      await openFile(
        path,
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      );
    } else if (act == 'share') {
      try {
        await Share.shareXFiles([XFile(path)], text: 'زيادة وعجز $day');
      } catch (_) {}
    } else if (act == 'sheet') {
      if (await _importMachineSheet() && mounted) {
        snack('اتحفظ الشيت الجديد. اعمل التقرير تاني.');
      }
    }
  }

  String _sysLiteLine(SysTotal sy) {
    final t = sy.tid != null ? terminals[sy.tid] : null;
    final label = t != null
        ? machineLabel(t.orderNum, t.unitName)
        : (sy.tid != null ? 'ترمنل ${sy.tid}' : sy.file);
    if (sy.tid == null) {
      return '⚠️ صورة سيستم ($label): مش قادر أقرا الترمنل - اضغط للمراجعة';
    }
    if (sy.amount == null) {
      return '⚠️ صورة سيستم ($label): مش قادر أقرا المبلغ - اضغط للمراجعة';
    }
    var tot = 0.0;
    var has = false;
    if (t != null) {
      for (final x in processedItems) {
        if (x.counts && x.amount > 0 && x.orderNum == t.orderNum) {
          tot += x.amount;
          has = true;
        }
      }
    }
    final amt = sy.amount!.toStringAsFixed(2);
    if (!has) {
      return '🖥️ صورة سيستم $label: $amt ج.م (لسه مفيش باتش للمقارنة)';
    }
    final d = round2(tot - sy.amount!);
    return d == 0
        ? '✅ صورة سيستم $label: $amt ج.م - مطابق للباتشات'
        : '⚠️ صورة سيستم $label: $amt ج.م - فرق ${d.toStringAsFixed(2)} عن مجموع الباتشات';
  }

  // سطر النتيجة لكل إيصال جديد (من نتيجة فحص التقفيل نفسها)
  String? _liteLine(ReceiptItem it) {
    if (it.userExcluded) return null;
    final name = baseName(it.path);
    if (it.ignoredDoc) return '⚠️ $name: شكله إيصال دفع/مستند مش باتش - راجعه';
    final label = it.orderNum != null
        ? '${machineLabel(it.orderNum, it.unitName)}${it.suffix != null ? ' (باتش ${it.suffix})' : ''}'
        : (it.unitName ?? name);
    final why = <String>[];
    if (it.reprintSummary) why.add('REPRINT/SUMMARY (إعادة طباعة/ملخص)');
    if (it.missingBatchClosed && !it.reprintSummary)
      why.add('مش مكتوب BATCH CLOSED');
    if (it.row == null) {
      why.add('الماكينة/الوحدة مش معروفة');
    } else if (it.weakId) {
      why.add('الماكينة اتحددت تلقائي - اتأكد منها');
    }
    if (it.how == 'extra-batch')
      why.add('الماكينة ظهرت قبل كده بمبلغ مختلف - اتحسبت باتش إضافي');
    if (it.amount <= 0) {
      why.add('مش قادر أقرا المبلغ');
    } else if (it.alt != null) {
      why.add(
        'قراءتين مختلفتين للمبلغ (${it.amount.toStringAsFixed(2)} و ${it.alt!.toStringAsFixed(2)})',
      );
    } else if (!it.ok) {
      why.add('المبلغ غير مؤكد');
    }
    if (it.dupSuspect) why.add('مشكوك إنه مكرر (نفس الماكينة ونفس المبلغ)');
    if (it.dateOdd) why.add('تاريخه ${it.date} والأغلب ${it.dateMain}');
    if (it.unusual != null) why.add(it.unusual!);
    final amt = it.amount > 0 ? ' (${it.amount.toStringAsFixed(2)} ج.م)' : '';
    if (why.isEmpty) return '✅ $label تمام$amt';
    return '⚠️ $label$amt: ${why.join('، ')}';
  }

  // لو التطبيق على الشاشة: SnackBar. غير كده: إشعار. ودايماً آخر نتيجة في مربع الحالة.
  Future<void> _quickNotify(
    List<String> lines, {
    String? openKey,
    List<String> badKeys = const <String>[],
    String? title, // v110: عنوان «أبيس 1 تمام» لما ماكينة تكمل
  }) async {
    final text = lines.join('\n');
    final bad = lines.any((l) => l.startsWith('⚠️'));
    final now = DateTime.now();
    final hm =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';
    if (mounted && !busy) {
      setState(() => status = 'آخر فحص تلقائي ($hm):\n$text');
    }
    // داخل التطبيق: SnackBar لو التطبيق ظاهر، وإشعار التليفون دايماً (ظاهر أو لأ)
    if (mounted && _life == AppLifecycleState.resumed) {
      try {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: w.Text(tr(text)),
            duration: Duration(seconds: bad ? 8 : 4),
          ),
        );
      } catch (_) {}
    }
    await postAutoNotify(
      tab: 'home',
      title:
          title ??
          '${bad ? '⚠️' : '✅'} A2R POS - فحص تلقائي${lines.length > 1 ? ' (${lines.length} ملفات)' : ''}',
      text: text,
      bad: bad,
      openKey: openKey,
      badKeys: badKeys,
    );
  }

  Future<void> _setAuto(bool v) async {
    homeAutoG = v;
    setState(() => autoScan = v);
    final cfg = _readCfg();
    cfg['autoScan'] = v;
    _writeCfg(cfg);
    if (v) {
      await ensureNotifPerm(context);
      try {
        final st = await Permission.manageExternalStorage.status;
        if (!st.isGranted) await Permission.manageExternalStorage.request();
      } catch (_) {}
      await askBatteryExempt(force: true);
      if (!mounted || !autoScan) return;
      _startAuto();
      if (!busy) {
        setState(
          () => status = 'الفحص التلقائي شغال: أي إيصال جديد هيتفحص لوحده وهيجيلك إشعار بالنتيجة.',
        );
      }
    } else {
      _stopAuto();
    }
  }

  String _periodLabel() => days == 0
      ? 'اليوم'
      : days == 1
      ? 'يومين'
      : days == 2
      ? '3 أيام'
      : 'الكل';

  Widget _statsRow() {
    final counted = processedItems
        .where(
          (e) =>
              !e.userExcluded &&
              !e.ignoredDoc &&
              e.ign != 'drop' &&
              e.amount > 0,
        )
        .toList();
    final total = counted.fold<double>(0, (a, e) => a + e.amount);
    final rv =
        processedItems.where((e) => e.needsReview).length +
        sysReads.where(_sysNeedsReview).length;
    return _statHero(
      context,
      Icons.payments_outlined,
      'الإجمالي',
      total.toStringAsFixed(2),
      [
        _statChip(
          Icons.receipt_long,
          'إيصالات',
          '${counted.length}',
          Colors.blueGrey,
        ),
        _statChip(
          Icons.warning_amber_rounded,
          'ناقص',
          '${missingTerminals.length}',
          kWarn,
          onTap: missingTerminals.isEmpty ? null : openClosingReport,
        ),
        _statChip(
          Icons.fact_check_outlined,
          'مراجعة',
          '$rv',
          kReviewTone,
          onTap: rv == 0 ? null : openReview,
        ),
      ],
    );
  }

  Widget _quickBtnBig(
    IconData icon,
    String label,
    VoidCallback? onTap, {
    bool primary = false,
  }) => _quickBtnG(context, icon, label, onTap, primary: primary, big: true);

  Future<void> pickFolder() async {
    final perm = await Permission.manageExternalStorage.request();
    if (!perm.isGranted) {
      setState(() => status = 'لازم تسمح بالوصول لكل الملفات الأول.');
      return;
    }
    if (!mounted) return;
    final res = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => FolderPicker(start: customDir ?? root)),
    );
    if (res != null) {
      saveFolder(res);
      setState(() => customDir = res);
    }
  }

  Future<void> pickOutFolder() async {
    final perm = await Permission.manageExternalStorage.request();
    if (!perm.isGranted) {
      setState(() => status = 'لازم تسمح بالوصول لكل الملفات الأول.');
      return;
    }
    if (!mounted) return;
    final res = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => FolderPicker(start: customOut ?? root)),
    );
    if (res != null) {
      try {
        final t = File('$res/.write_test')..writeAsStringSync('x');
        t.deleteSync();
      } catch (_) {
        setState(() => status = 'مش قادر أكتب في الفولدر ده: $res');
        return;
      }
      saveOutDir(res);
      setState(() {
        customOut = res;
        outputDir = res;
      });
    }
  }

  Future<void> pickManualImages() async {
    try {
      final paths = await pickFilesViaChooser(
        context,
        mime: 'image/*',
        title: 'اختر تطبيق المعرض',
        prefKey: 'defImage',
      );
      if (paths == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: w.Text(
                'منتقي الصور مش متاح في النسخة دي (الجزء الـ native ناقص).',
              ),
            ),
          );
        }
        return;
      }
      if (paths.isNotEmpty) await runFullPipeline(manualPaths: paths);
    } catch (e) {
      _dbg('pickManualImages error: $e');
    }
  }

  void useDefaultOut() {
    saveOutDir(null);
    setState(() {
      customOut = null;
      outputDir = defaultOutputDir;
    });
  }

  Future<void> openFolder(String path) async {
    try {
      Directory(path).createSync(recursive: true);
    } catch (_) {}
    try {
      if (await chooseAndOpenFolder(context, path)) return;
    } catch (_) {}
    await Clipboard.setData(ClipboardData(text: path));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('مقدرتش أفتح الفولدر. المسار اتنسخ: $path')),
    );
  }

  // إرسال الإكسيل والـ PDF (المستخدم بيختار واتساب من قايمة المشاركة)
  Future<void> sendToWhatsApp() async {
    final x = latestOutput('.xlsx');
    final p = latestOutput('.pdf');
    final files = <XFile>[if (x != null) XFile(x), if (p != null) XFile(p)];
    if (files.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            reviewHold
                ? 'خلّص مراجعة الإيصالات اللي عليها ⚠️ الأول، وبعدها الإكسيل والـ PDF هيتعملوا.'
                : 'لم يتم إنشاء ملفات بعد لمشاركتها.',
          ),
        ),
      );
      return;
    }
    if (!await confirmSend(
      context,
      review: processedItems.where((e) => e.needsReview).length,
      missing: missingTerminals.length,
    )) {
      return;
    }
    await Share.shareXFiles(files, text: 'تقرير إيصالات الإسكندرية');
  }

  // أحدث ملف إخراج (إكسيل/PDF): من آخر معالجة، أو آخر ملف "الاسكندريه ..." في فولدر الإخراج
  String? latestOutput(String ext) {
    // لسه فيه إيصالات محتاجة مراجعة: ما نعرضش ملف قديم ممكن يكون إجمالياته غلط
    if (ext == '.pdf' &&
        pendingPdfImageChoices(processedItems.where((r) => r.counts))
            .isNotEmpty)
      return null;
    if (reviewHold &&
        (ext == '.xlsx' ? kHoldExcelUntilReviewed : kHoldPdfUntilReviewed))
      return null;
    final cur = ext == '.xlsx' ? standardXlsxPath : generatedPdfPath;
    if (cur != null && File(cur).existsSync()) return cur;
    try {
      final d = Directory(outputDir);
      if (!d.existsSync()) return null;
      final fs =
          d.listSync().whereType<File>().where((f) {
            final n = _normAr(baseName(f.path));
            return n.endsWith(ext) && n.contains('اسكندري');
          }).toList()..sort(
            (a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()),
          );
      return fs.isEmpty ? null : fs.first.path;
    } catch (_) {
      return null;
    }
  }

  Future<void> openFile(String? path, String mime) async {
    if (path == null || !File(path).existsSync()) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('الملف مش موجود. شغّل المعالجة الأول.')),
      );
      return;
    }
    try {
      final ok = await _chan.invokeMethod<bool>('openFile', {
        'path': path,
        'mime': mime,
      });
      if (ok == true) return;
    } catch (_) {}
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('مفيش برنامج يفتح الملف ده.')));
  }

  bool _isAppOutput(String path) {
    final n = baseName(path);
    final l = n.toLowerCase();
    return n == 'review_report.txt' ||
        n == 'ocr_debug.txt' ||
        ((l.endsWith('.xlsx') || l.endsWith('.pdf')) &&
            _normAr(n).contains('اسكندري'));
  }

  Future<bool> _confirm(String title, String body) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('مسح'),
          ),
        ],
      ),
    );
    return r == true;
  }

  // مسح الكل: ملفات فولدر الإخراج + الصور المرتبة
  Future<void> clearAll() async {
    final protectedDirs = <String>{
      root,
      baseDir,
      '$root/Download',
      '$root/Documents',
      '$root/DCIM',
      '$root/Pictures',
    };
    final isProtected = protectedDirs.contains(outputDir);
    final outFiles = <File>[];
    try {
      final d = Directory(outputDir);
      if (d.existsSync()) {
        for (final e in d.listSync().whereType<File>()) {
          if (!isProtected || _isAppOutput(e.path)) outFiles.add(e);
        }
      }
    } catch (_) {}
    final rawFiles = <File>[];
    try {
      final d = Directory(rawImagesDir);
      if (d.existsSync()) rawFiles.addAll(d.listSync().whereType<File>());
    } catch (_) {}
    if (outFiles.isEmpty && rawFiles.isEmpty) {
      setState(() => status = 'مفيش حاجة للمسح.');
      return;
    }
    final ok = await _confirm(
      'مسح الكل',
      'هتتمسح ${outFiles.length} ملف من الإخراج:\n$outputDir\n\n'
          'و ${rawFiles.length} صورة من الصور المرتبة.'
          '${isProtected ? '\n\n(فولدر الإخراج ده عام، فهيتمسح بس ملفات التطبيق منه)' : ''}',
    );
    if (!ok) return;
    var n = 0;
    for (final f in [...outFiles, ...rawFiles]) {
      try {
        f.deleteSync();
        n++;
      } catch (_) {}
    }
    try {
      Directory('$baseDir/.scans').deleteSync(recursive: true);
    } catch (_) {}
    await clearScanCache();
    deleteClosingState();
    setState(() {
      processedItems.clear();
      sysReads.clear();
      missingTerminals = [];
      warnings.clear();
      standardXlsxPath = null;
      generatedPdfPath = null;
      extraPdfPaths = [];
      reviewHold = false;
      status = 'تم مسح $n ملف.';
    });
  }

  Future<void> openReview() async {
    final list = processedItems.where((e) => e.needsReview).toList();
    if (list.isEmpty) {
      final badSys = sysReads.where(_sysNeedsReview).toList();
      if (badSys.isNotEmpty) {
        await editSysTotal(badSys.first);
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('مفيش إيصالات محتاجة مراجعة.')),
      );
      return;
    }
    ReceiptItem? asSys; // v109
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => ReviewPage(
          items: list,
          allItems: processedItems,
          systems: sysReads,
          sysLineOf: _sysLineOf,
          onAsSystem: (it) => asSys = it,
        ),
      ),
    );
    if (changed == true) {
      await _refresh();
    } else if (mounted) {
      setState(() {});
    }
    if (asSys != null && mounted) await _asSystemAfterReview(asSys!);
  }

  // v109: «دي صورة سيستم» من ⋮ شاشة مراجعة الباتش (بعد ما الشاشة تتقفل)
  Future<void> _asSystemAfterReview(ReceiptItem it) async {
    final cur = processedItems.contains(it)
        ? it
        : processedItems.firstWhere(
            (x) =>
                (it.key.isNotEmpty && x.key == it.key) || x.path == it.path,
            orElse: () => it,
          );
    await markReceiptAsSystem(cur);
  }

  // القلم: شاشة كاملة فيها الإيصال بزوم + تعديل المبلغ والماكينة
  Future<void> editReceipt(ReceiptItem item) async {
    // القايمة اللي ظاهرة قدامك (بنفس الفلتر والبحث والترتيب) علشان تسحب يمين/شمال بين الباتشات
    final rvCount = processedItems.where((e) => e.needsReview).length;
    var list = _visibleItems(reviewOnly && rvCount > 0);
    var at = list.indexOf(item);
    if (at < 0) {
      list = List<ReceiptItem>.from(processedItems);
      at = list.indexOf(item);
    }
    if (at < 0) {
      list = [item];
      at = 0;
    }
    ReceiptItem? asSys; // v109
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => ReviewPage(
          items: list,
          allItems: processedItems,
          systems: sysReads,
          single: true,
          initialIndex: at,
          sysLineOf: _sysLineOf,
          onAsSystem: (it) => asSys = it,
        ),
      ),
    );
    if (changed == true) {
      await _refresh();
    } else if (mounted) {
      setState(() {});
    }
    if (asSys != null && mounted) await _asSystemAfterReview(asSys!);
  }

  // إعادة قراءة الترمنل يدوي (من قايمة التلات نقط): بيجرّب الصورة زي ما هي، محسّنة، ومدوّرة
  // الاتجاهات الأربعة. لو لقى ترمنل معروف بيثبّته للباتش ويدوّر الصورة لو لزم.
  Future<void> reReadTerminal(ReceiptItem item) async {
    if (busy) return;
    final msg = ScaffoldMessenger.of(context);
    msg.hideCurrentSnackBar();
    msg.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 30),
        content: w.Text(
          _l(context, 'بعيد قراءة الترمنل...', 'Re-reading terminal...'),
        ),
      ),
    );
    final recognizer = TextRecognizer(script: TextRecognitionScript.latin);
    Analysis? found;
    var foundDeg = 0;
    try {
      Directory(tmpDir).createSync(recursive: true);
      for (final deg in const [0, 90, 270, 180]) {
        for (final enhance in const [false, true]) {
          final tp = '$tmpDir/retid_$deg.jpg';
          try {
            if (!await fixImageAsync(item.path, tp, deg)) continue;
            var rp = tp;
            if (enhance) {
              rp = '$tmpDir/retid_${deg}_enh.jpg';
              await enhanceImageAsync(tp, rp);
            }
            final res = await recognizer.processImage(
              InputImage.fromFilePath(rp),
            );
            final a = analyzeLines(toLines(res));
            if (a.tid == null ||
                a.how == 'name/merchant' ||
                terminals[a.tid] == null)
              continue;
            // لازم نفس الوحدة اللي التطبيق حدّدها قبل كده (لو كانت متحددة)
            if (item.row != null && terminals[a.tid]!.excelRow != item.row)
              continue;
            found = a;
            foundDeg = deg;
            break;
          } catch (_) {}
        }
        if (found != null) break;
      }
    } finally {
      await recognizer.close();
    }
    if (!mounted) return;
    msg.hideCurrentSnackBar();
    final f = found;
    if (f == null) {
      msg.showSnackBar(
        SnackBar(
          content: w.Text(
            _l(
              context,
              'مقدرتش أقرا الترمنل. افتح الباتش واختار الماكينة يدوي.',
              'Could not read the terminal. Open the batch and pick the machine manually.',
            ),
          ),
        ),
      );
      return;
    }
    final info = terminals[f.tid]!;
    final clash = processedItems.any(
      (x) =>
          x != item &&
          x.counts &&
          x.suffix == null &&
          x.tid == f.tid &&
          x.orderNum == info.orderNum,
    );
    if (clash) {
      msg.showSnackBar(
        SnackBar(
          content: w.Text(
            _l(
              context,
              'الترمنل ${f.tid} (ماكينة ${info.orderNum}) اتقرا، بس ماكينة ${info.orderNum} موجودة في إيصال تاني. افتح الباتش وراجعه.',
              'Terminal ${f.tid} (machine ${info.orderNum}) was read, but that machine is already used by another receipt. Open the batch to review.',
            ),
          ),
        ),
      );
      return;
    }
    if (foundDeg != 0) {
      try {
        await fixImageAsync(item.path, item.path, foundDeg);
        await FileImage(File(item.path)).evict();
        imageCache.clear();
      } catch (_) {}
    }
    item.tid = f.tid;
    item.orderNum = info.orderNum;
    item.row = info.excelRow;
    item.unitName = info.unitName;
    item.how = 'terminal';
    saveFix(item);
    msg.showSnackBar(
      SnackBar(
        content: w.Text(
          _l(
            context,
            '✅ الترمنل ${f.tid} - ماكينة ${info.orderNum} (${info.unitName})',
            '✅ Terminal ${f.tid} - machine ${info.orderNum} (${info.unitName})',
          ),
        ),
      ),
    );
    await _refresh();
  }

  // إعادة فحص صورة واحدة بس (تمسح كاش الصورة دي فقط وتعيد قراءتها بدون مسح باقي الكاش)
  Future<void> rescanSingleReceipt(ReceiptItem item) async {
    if (busy) return;
    final msg = ScaffoldMessenger.of(context);
    msg.hideCurrentSnackBar();
    msg.showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 30),
        content: w.Text(
          _l(context, 'جاري إعادة فحص الصورة...', 'Rescanning image...'),
        ),
      ),
    );
    await loadScanCache();
    if (item.key.isNotEmpty) {
      _scanCache.remove(item.key);
      await saveScanCache();
    }
    final rec = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      Directory(tmpDir).createSync(recursive: true);
      // v106: لو فيه نتيجة سكنر يدوي محفوظة بتتقرا هي (مش الصورة المستلمة)
      final ocrSrc = ocrImageOf(item.path);
      final res = await rec.processImage(InputImage.fromFilePath(ocrSrc));
      final a = analyzeLines(toLines(res));
      double? alt;
      var hasBatchClosed = _hasBatchClosedText(res.text);
      var hasReprint = RegExp(
        r'REPRINT|SUMMARY|DUPLICATE',
        caseSensitive: false,
      ).hasMatch(res.text.toUpperCase());
      if (_needSecondRead(a, res.text, hasReprint)) {
        try {
          final ep = '$tmpDir/rescan_enh.jpg';
          await enhanceImageAsync(ocrSrc, ep);
          final res2 = await rec.processImage(InputImage.fromFilePath(ep));
          final a2 = analyzeLines(toLines(res2));
          if (_hasBatchClosedText(res2.text)) hasBatchClosed = true;
          if (RegExp(
            r'REPRINT|SUMMARY|DUPLICATE',
            caseSensitive: false,
          ).hasMatch(res2.text.toUpperCase()))
            hasReprint = true;
          alt = mergeSecondRead(a, a2);
        } catch (_) {}
      }
      item.tid = a.tid;
      item.orderNum = a.tid != null ? terminals[a.tid]?.orderNum : null;
      item.row = a.row;
      item.unitName = a.unitName;
      item.amount = a.val;
      item.date = a.date ?? item.date;
      item.ok = a.ok;
      item.how = a.how;
      item.batches = a.batches;
      item.alt = alt;
      item.txn = a.txn;
      item.cands = a.cands;
      item.multiNote = a.multiNote;
      item.nearNote = a.nearNote;
      item.reprintSummary = hasReprint;
      item.missingBatchClosed = !hasBatchClosed;
      if (item.key.isNotEmpty) {
        _cachePut(item.key, {
          ..._receiptToCache(item, null),
          if (ocrSrc != item.path) 'ed': sourceIdentity(ocrSrc),
        });
        await saveScanCache();
        // تصحيح محفوظ قديم (زي مبلغ متسجل قبل السكنر) يتحدّث بالقراءة الجديدة علشان التقفيل الجاي ميرجّعهوش
        if (loadFixes().containsKey(item.key)) saveFix(item);
      }
      if (ocrSrc != item.path) _dbg('RESCAN_EDITED ${item.key} amt=${item.amount}');
      if (!mounted) return;
      msg.hideCurrentSnackBar();
      msg.showSnackBar(
        SnackBar(
          content: w.Text(
            _l(
              context,
              '✅ تم إعادة الفحص: ${item.amount.toStringAsFixed(2)} ج.م',
              '✅ Rescanned: ${item.amount.toStringAsFixed(2)} EGP',
            ),
          ),
        ),
      );
      await _refresh();
    } catch (e) {
      if (mounted) {
        msg.hideCurrentSnackBar();
        msg.showSnackBar(SnackBar(content: w.Text('فشل إعادة الفحص: $e')));
      }
    } finally {
      await rec.close();
    }
  }

  // v106: «دي صورة سيستم» من ⋮ كارت الباتش: الصورة تتشال من الباتشات وتتقرا كصورة سيستم
  // (نفس قراءة صورة السيستم). القرار بيتحفظ للتقفيل الجاي، وبيرجع بـ «دي صورة باتش» من صفحة صور السيستم.
  Future<void> markReceiptAsSystem(ReceiptItem item) async {
    if (busy) return;
    var key = item.key;
    if (key.isEmpty) {
      try {
        key = '${baseName(item.path)}:${File(item.path).lengthSync()}';
      } catch (_) {}
    }
    final msg = ScaffoldMessenger.of(context);
    if (key.isEmpty || !File(item.path).existsSync()) {
      msg.showSnackBar(const SnackBar(content: w.Text('الصورة مش موجودة.')));
      return;
    }
    final ok = await _confirm(
      'دي صورة سيستم',
      'الصورة دي هتتشال من الباتشات وتتقرا كصورة سيستم.\n'
          'لو غلط: صفحة صور السيستم ← ⋮ ← «دي صورة باتش».',
    );
    if (!ok || !mounted) return;
    msg.hideCurrentSnackBar();
    msg.showSnackBar(
      const SnackBar(
        duration: Duration(seconds: 30),
        content: w.Text('بقرا الصورة كصورة سيستم...'),
      ),
    );
    final rec = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      final srcName = key.contains(':')
          ? key.substring(0, key.lastIndexOf(':'))
          : baseName(item.path);
      // نسخة ثابتة (صورة الباتش اسمها رقم الماكينة وممكن تتكتب عليها في التقفيل الجاي)
      final dir = Directory('$baseDir/.sys_moved')..createSync(recursive: true);
      final dst = '${dir.path}/$srcName';
      if (item.path != dst) File(item.path).copySync(dst);
      final res = await rec.processImage(InputImage.fromFilePath(dst));
      var sp = parseSysConsole(
        res.text,
        srcName,
        rt: res,
        path: dst,
        force: true,
      )!;
      Directory(tmpDir).createSync(recursive: true);
      sp = await _sysSecondRead(sp, dst, '$tmpDir/asys_enh.jpg', rec);
      sp.srcKey = key;
      applySysFix(sp);
      saveKindOverride(key, 'sys');
      await loadScanCache();
      _cachePut(key, {'k': 'console', 'v109': true, 'v112': true, 'v113': true, 'v114r': true, ...sp.toJson()});
      await saveScanCache();
      final oldPath = item.path;
      if (!mounted) return;
      setState(() {
        processedItems.remove(item);
        sysReads.removeWhere((x) => x.srcKey == key);
        sysReads.add(sp);
      });
      // نسخة الباتش اللي في raw_images بس (الصورة الأصلية في الواتساب مبتتلمسش)
      if (oldPath.startsWith('$rawImagesDir/') && oldPath != dst) {
        try {
          File(oldPath).deleteSync();
        } catch (_) {}
      }
      _dbg('KIND_SYS $key tid=${sp.tid} amt=${sp.amount}');
      _saveClosing(force: true);
      msg.hideCurrentSnackBar();
      msg.showSnackBar(
        SnackBar(
          content: w.Text(
            '✅ اتنقلت لصور السيستم: ${sp.tid ?? 'الترمنل مش مقروء'} • ${sp.amount != null ? _fmtMoney(sp.amount!) : 'المبلغ مش مقروء'}',
          ),
        ),
      );
      await _refresh();
    } catch (e) {
      if (mounted) {
        msg.hideCurrentSnackBar();
        msg.showSnackBar(SnackBar(content: w.Text('فشل النقل: $e')));
      }
    } finally {
      await rec.close();
    }
  }

  // v106: «دي صورة باتش» من ⋮ كارت صورة السيستم: الصورة تتشال من صور السيستم وتتقرا باتش من جديد.
  Future<void> markSystemAsBatch(SysTotal s) async {
    if (busy) return;
    final msg = ScaffoldMessenger.of(context);
    final img = _sysImagePath(s);
    final key = sysSourceKey(s);
    if (img == null || key == null) {
      msg.showSnackBar(const SnackBar(content: w.Text('الصورة مش موجودة.')));
      return;
    }
    final ok = await _confirm(
      'دي صورة باتش',
      'الصورة دي هتتشال من صور السيستم وتتقرا باتش.\n'
          'لو غلط: كارت الباتش ← ⋮ ← «دي صورة سيستم».',
    );
    if (!ok || !mounted) return;
    msg.hideCurrentSnackBar();
    msg.showSnackBar(
      const SnackBar(
        duration: Duration(seconds: 30),
        content: w.Text('بقرا الصورة كباتش...'),
      ),
    );
    final rec = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      final srcName = key.contains(':')
          ? key.substring(0, key.lastIndexOf(':'))
          : baseName(img);
      Directory(rawImagesDir).createSync(recursive: true);
      final dst = '$rawImagesDir/wa_$srcName';
      if (img != dst) File(img).copySync(dst);
      final res = await rec.processImage(InputImage.fromFilePath(dst));
      final a = analyzeLines(toLines(res));
      double? alt;
      var hasBatchClosed = _hasBatchClosedText(res.text);
      var hasReprint = RegExp(
        r'REPRINT|SUMMARY|DUPLICATE',
        caseSensitive: false,
      ).hasMatch(res.text.toUpperCase());
      if (_needSecondRead(a, res.text, hasReprint)) {
        try {
          Directory(tmpDir).createSync(recursive: true);
          final ep = '$tmpDir/abat_enh.jpg';
          await enhanceImageAsync(dst, ep);
          final res2 = await rec.processImage(InputImage.fromFilePath(ep));
          final a2 = analyzeLines(toLines(res2));
          if (_hasBatchClosedText(res2.text)) hasBatchClosed = true;
          if (RegExp(
            r'REPRINT|SUMMARY|DUPLICATE',
            caseSensitive: false,
          ).hasMatch(res2.text.toUpperCase()))
            hasReprint = true;
          alt = mergeSecondRead(a, a2);
        } catch (_) {}
      }
      final item = ReceiptItem(
        path: dst,
        tid: a.tid,
        orderNum: a.tid != null ? terminals[a.tid]?.orderNum : null,
        row: a.row,
        unitName: a.unitName,
        amount: a.val,
        date: a.date,
        key: key,
        ok: a.ok,
        how: a.how,
        batches: a.batches,
        alt: alt,
        reprintSummary: hasReprint,
        missingBatchClosed: !hasBatchClosed,
      );
      item.txn = a.txn;
      item.cands = a.cands;
      item.multiNote = a.multiNote;
      item.nearNote = a.nearNote;
      saveKindOverride(key, 'batch');
      await loadScanCache();
      _cachePut(key, {..._receiptToCache(item, null), 'g96': true});
      await saveScanCache();
      applyReceiptFix(item, loadFixes(), key);
      if (!mounted) return;
      setState(() {
        sysReads.remove(s);
        sysReads.removeWhere((x) => x.srcKey == key);
        processedItems.removeWhere((x) => x.key == key);
        processedItems.add(item);
      });
      _dbg('KIND_BATCH $key tid=${item.tid} amt=${item.amount}');
      _saveClosing(force: true);
      msg.hideCurrentSnackBar();
      msg.showSnackBar(
        SnackBar(
          content: w.Text(
            '✅ اتنقلت للباتشات: ${item.tid ?? 'الماكينة مش مقروءة'} • ${item.amount.toStringAsFixed(2)} ج.م',
          ),
        ),
      );
      await _refresh();
    } catch (e) {
      if (mounted) {
        msg.hideCurrentSnackBar();
        msg.showSnackBar(SnackBar(content: w.Text('فشل النقل: $e')));
      }
    } finally {
      await rec.close();
    }
  }

  Widget _sysCard(SysTotal s) {
    final t = s.tid != null ? terminals[s.tid] : null;
    final nm = t != null
        ? machineLabel(t.orderNum, t.unitName)
        : (s.tid != null ? 'ترمنل ${s.tid}' : s.file);
    final bad = _sysNeedsReview(s);
    final imgPath = _sysImagePath(s);
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 2),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: bad
              ? kReviewTone
              : Theme.of(context).colorScheme.outlineVariant,
          width: bad ? 1.5 : 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        dense: true,
        visualDensity: VisualDensity.compact,
        contentPadding: const EdgeInsetsDirectional.fromSTEB(10, 2, 8, 2),
        onTap: () => editSysTotal(s),
        leading: imgPath != null
            ? ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.file(
                  File(imgPath),
                  width: 44,
                  height: 44,
                  cacheWidth: 132,
                  fit: BoxFit.cover,
                ),
              )
            : const Icon(Icons.desktop_windows_outlined, size: 32),
        title: w.Text(
          '🖥️ $nm',
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        subtitle: w.Text(
          '${s.amount != null ? '${_fmtMoney(s.amount!)} ج.م' : '⚠️ المبلغ غير مقروء'}'
          '${s.tid == null ? ' • ⚠️ الترمنل غير مقروء' : ''}'
          '${s.txn != null ? ' • إلكترونية: ${s.txn}' : ''}'
          '${s.tidFixFrom != null ? ' • اتقرا ${s.tidFixFrom} واتصحح ${s.unitCode != null ? 'بكود الوحدة ${s.unitCode}' : 'بالمبلغ'}' : ''}'
          '${s.tidByAmt ? ' • الترمنل مش مقروء واتحدد بالمبلغ' : ''}'
          '${s.review != null ? ' • ⚠️ ${s.review}' : ''}',
          style: const TextStyle(fontSize: kFsSm),
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              bad ? Icons.warning_amber : Icons.check_circle,
              color: bad
                  ? _tintBorder(context, kReviewTone)
                  : _tone(context, kOk),
            ),
            // v109: نفس ⋮ كارت صفحة صور السيستم
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'edit') editSysTotal(s);
                if (v == 'open' && imgPath != null) _openSysImage(context, imgPath);
                if (v == 'share' && imgPath != null) {
                  Share.shareXFiles([XFile(imgPath)], text: nm);
                }
                if (v == 'asBatch') markSystemAsBatch(s);
              },
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'edit', child: w.Text('تعديل')),
                if (imgPath != null)
                  const PopupMenuItem(value: 'open', child: w.Text('فتح الصورة')),
                if (imgPath != null)
                  const PopupMenuItem(value: 'share', child: w.Text('إرسال الصورة')),
                if (imgPath != null)
                  PopupMenuItem(
                    value: 'asBatch',
                    enabled: !busy,
                    child: const w.Text('دي صورة باتش'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void useWhatsApp() {
    saveFolder(null);
    setState(() => customDir = null);
  }

  // نقل ملفات التقفيل (الإكسيل والـ PDF) لفولدر أختاره من التليفون
  Future<void> transferOutputs() async {
    final paths = <String>[
      if (latestOutput('.xlsx') != null) latestOutput('.xlsx')!,
      if (latestOutput('.pdf') != null) latestOutput('.pdf')!,
      ...extraPdfPaths,
    ];
    final moved = await transferFilesViaPicker(context, paths.toSet().toList());
    if (moved == null || !mounted) return;
    setState(() {
      if (moved[standardXlsxPath] != null)
        standardXlsxPath = moved[standardXlsxPath];
      if (moved[generatedPdfPath] != null)
        generatedPdfPath = moved[generatedPdfPath];
      extraPdfPaths = extraPdfPaths.map((p) => moved[p] ?? p).toList();
    });
  }

  // ملخص العد (زي رسالة "اكتمل العد" في إيصالات الدفع): صور، اتسمّى، إجمالي
  String _countLine() {
    final counted = processedItems
        .where(
          (e) =>
              !e.userExcluded &&
              !e.ignoredDoc &&
              e.ign != 'drop' &&
              e.amount > 0,
        )
        .toList();
    final total = counted.fold<double>(0, (a, e) => a + e.amount);
    final named = processedItems
        .where((e) => e.tid != null && e.orderNum != null && !e.userExcluded)
        .length;
    final rv =
        processedItems.where((e) => e.needsReview).length +
        sysReads.where(_sysNeedsReview).length;
    return '${processedItems.length} صورة، $named اتسمّى، إجمالي ${total.toStringAsFixed(2)}'
        '${missingTerminals.isNotEmpty ? ' (ناقص ${missingTerminals.length} ماكينة)' : ''}'
        '${rv > 0 ? ' ($rv للمراجعة)' : ''}';
  }

  // "الباقي صح": يعلّم كل إيصالات المراجعة صح مرة واحدة (زي إيصالات الدفع)
  Future<void> _markRestOk() async {
    final list = processedItems.where((e) => e.needsReview).toList();
    if (list.isEmpty) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('الباقي صح'),
        content: Text('هتعلّم ${list.length} إيصال على إنهم صح؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('لا'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('تمام'),
          ),
        ],
      ),
    );
    if (yes != true) return;
    var skipped = 0;
    for (final it in list) {
      if (it.dupSuspect) {
        keepAsExtraBatch(it, processedItems);
      } else if (it.dateOdd) {
        it.dateFix = it.date;
        it.dateOdd = false;
        saveFix(it);
      } else if (it.amount <= 0 || it.row == null) {
        skipped++;
      } else {
        it.ok = true;
        it.alt = null;
        it.unusual = null;
        it.userExcluded = false;
        it.ignoredDoc = false;
        it.reprintSummary = false;
        it.missingBatchClosed = false;
        if (it.how != 'extra-batch') it.how = 'manual';
        saveFix(it);
      }
    }
    await _refresh();
    if (skipped > 0 && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: w.Text(
            _l(
              context,
              '$skipped إيصال ناقصه مبلغ أو ماكينة، كمّلهم من القلم.',
              '$skipped receipt(s) are missing an amount or machine; fill them in with the pencil.',
            ),
          ),
        ),
      );
    }
  }

  Future<void> shareOneReceipt(ReceiptItem item) async {
    if (!File(item.path).existsSync()) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('الصورة مش موجودة.')));
      return;
    }
    await Share.shareXFiles(
      [XFile(item.path)],
      text: item.orderNum != null
          ? machineLabel(item.orderNum, item.unitName)
          : baseName(item.path),
    );
  }

  Future<void> rebuildFiles({bool lite = false}) async {
    setState(
      () => status = lite
          ? 'جاري تحديث النتائج (فحص خفيف)...'
          : 'جاري توليد الملفات وتحديث الشيتات...',
    );
    final dateCounts = <String, int>{};
    for (final r in processedItems) {
      if (r.date != null) {
        dateCounts[r.date!] = (dateCounts[r.date!] ?? 0) + 1;
      }
    }
    String reportDate = "اليوم";
    if (dateCounts.isNotEmpty) {
      reportDate = dateCounts.entries
          .reduce((a, b) => a.value > b.value ? a : b)
          .key;
    }

    // 1. ملفات الـ PDF المجمعة: واحد ليوم التقفيل، وواحد لكل يوم تاني لو فيه إيصالات بتاريخ مختلف
    processedItems.sort((a, b) {
      final c = (a.orderNum ?? 99).compareTo(b.orderNum ?? 99);
      return c != 0 ? c : (a.suffix ?? 1).compareTo(b.suffix ?? 1);
    });
    final mainItems = processedItems
        .where((r) => r.counts && (r.date == null || r.date == reportDate))
        .toList();
    checkUnusual(mainItems, reportDate);
    final otherByDate = <String, List<ReceiptItem>>{};
    for (final r in processedItems) {
      if (r.counts && r.date != null && r.date != reportDate) {
        otherByDate.putIfAbsent(r.date!, () => <ReceiptItem>[]).add(r);
      }
    }
    // الفحص الخفيف: نفس الحسابات (الناقص + التقرير + غير المعتاد) من غير بناء الـ PDF ولا الإكسيل
    if (lite) {
      final ignoreL = loadIgnoredMachines();
      final foundL = mainItems
          .where((e) => e.amount > 0)
          .map((e) => e.orderNum)
          .whereType<int>()
          .toSet();
      missingTerminals = [
        for (var i = 1; i <= machineCount; i++)
          if (numToTid[i] != null &&
              !(terminals[numToTid[i]]?.spare ?? true) &&
              !foundL.contains(i) &&
              !ignoreL.contains(i))
            i,
      ];
      writeReport(reportDate);
      reviewHold =
          processedItems.any((e) => e.needsReview) &&
          (kHoldExcelUntilReviewed || kHoldPdfUntilReviewed);
      _saveClosing(force: true);
      setState(
        () => status =
            'تم فحص خفيف: ${_countLine()}\n'
                '• من غير بناء الإكسيل والـ PDF (اضغط "فحص التقفيل" لبنائهم).' +
            (sourceNote.isEmpty ? '' : '\n$sourceNote'),
      );
      return;
    }
    // الإكسيل والـ PDF مبيتعملوش لحد ما كل الإيصالات اللي محتاجة مراجعة تتصحح
    // (باتش غلط / ماكينة أو مبلغ مش متحدد / مكرر مشكوك فيه / تاريخ مختلف...)
    final pendingRv = processedItems.where((e) => e.needsReview).toList();
    final holdXlsx = kHoldExcelUntilReviewed && pendingRv.isNotEmpty;
    final imageChoices = pendingPdfImageChoices([
      ...mainItems,
      for (final v in otherByDate.values) ...v,
    ]);
    final financialPdfHold = kHoldPdfUntilReviewed && pendingRv.isNotEmpty;
    final holdPdf = financialPdfHold || imageChoices.isNotEmpty;
    reviewHold = holdXlsx || financialPdfHold;
    Future<String?> buildPdf(
      List<ReceiptItem> items,
      File out,
    ) => buildReceiptPdf(
      items,
      out,
      onProgress: (n) {
        if (mounted)
          setState(
            () => status =
                'جاري تجهيز صفحات الـ PDF ($n / ${processedItems.length})...',
          );
      },
    );

    final pdfOutFile = File('$outputDir/الاسكندريه $reportDate.pdf');
    extraPdfPaths = [];
    if (holdPdf) {
      generatedPdfPath = null;
    } else {
      generatedPdfPath = await buildPdf(mainItems, pdfOutFile);
      for (final e in otherByDate.entries) {
        final f = File('$outputDir/الاسكندريه ${e.key}.pdf');
        final selected = await buildPdf(e.value, f);
        if (selected != null) extraPdfPaths.add(selected);
      }
    }

    // حساب إجماليات كل وحدة
    final unitTotals = <int, double>{};
    for (var r = 2; r <= 11; r++) {
      unitTotals[r] = 0.0;
    }
    // عدد الأجهزة الفعلي لكل وحدة: كل جهاز بيتعدّ مرة واحدة حتى لو عمل أكتر من باتش في اليوم
    final unitDevices = <int, Set<String>>{};
    for (final item in mainItems) {
      if (item.row != null && item.amount > 0) {
        unitTotals[item.row!] = (unitTotals[item.row!] ?? 0.0) + item.amount;
        unitDevices
            .putIfAbsent(item.row!, () => <String>{})
            .add('${item.orderNum ?? item.tid ?? item.path}');
      }
    }
    final unitCounts = <int, int>{
      for (final e in unitDevices.entries) e.key: e.value.length,
    };

    // الإكسيل: نفس القالب بالظبط، بنكتب بس عمود C (عدد الأجهزة) و D (مبلغ كل وحدة) و F (الإجمالي)
    var xlsxLine = '• تم توليد الإكسيل: الاسكندريه $reportDate.xlsx';
    standardXlsxPath = null;
    final tpl = holdXlsx ? null : await loadTemplateBytes();
    if (holdXlsx) {
      xlsxLine = '• ⏸️ الإكسيل لسه ما اتعملش.';
    } else if (tpl == null) {
      xlsxLine = '⚠️ قالب "الاسكندريه 00.xlsx" مش موجود في فولدر A2R@POS (ولا مضاف للتطبيق)، فمتعملش إكسيل.';
    } else {
      try {
        final outBytes = fillTemplate(tpl, unitTotals, unitCounts);
        final stdFile = File('$outputDir/الاسكندريه $reportDate.xlsx');
        stdFile.createSync(recursive: true);
        stdFile.writeAsBytesSync(outBytes);
        standardXlsxPath = stdFile.path;
      } catch (e) {
        xlsxLine = '⚠️ فشل ملء القالب: $e';
      }
    }

    final ignore = loadIgnoredMachines();
    final foundOrders = mainItems
        .where((e) => e.amount > 0)
        .map((e) => e.orderNum)
        .whereType<int>()
        .toSet();
    missingTerminals = [
      for (var i = 1; i <= machineCount; i++)
        if (numToTid[i] != null &&
            !(terminals[numToTid[i]]?.spare ?? true) &&
            !foundOrders.contains(i) &&
            !ignore.contains(i))
          i,
    ];
    writeReport(reportDate);
    _saveClosing(force: true);

    final noMachine = pendingRv
        .where((e) => !e.ignoredDoc && (e.row == null || e.orderNum == null))
        .length;
    final noAmount = pendingRv
        .where((e) => !e.ignoredDoc && e.amount <= 0)
        .length;
    final holdLine = pendingRv.isEmpty
        ? ''
        : (holdXlsx || financialPdfHold)
        ? '\n⏸️ لسه ${pendingRv.length} إيصال محتاج مراجعة'
              '${noMachine > 0 ? ' ($noMachine من غير ماكينة محددة)' : ''}'
              '${noAmount > 0 ? ' ($noAmount من غير مبلغ مقروء)' : ''}'
              ' - الإكسيل والـ PDF هيتعملوا تلقائي أول ما تخلّصهم.'
        : '\n⚠️ لسه ${pendingRv.length} إيصال محتاج مراجعة'
              '${noMachine > 0 ? ' ($noMachine من غير ماكينة محددة)' : ''}'
              '${noAmount > 0 ? ' ($noAmount من غير مبلغ مقروء)' : ''}'
              ' - الإكسيل والـ PDF اتعملوا بالأرقام الحالية، وهيتحدّثوا تلقائي بعد ما تراجعهم.';

    setState(
      () => status =
          'اكتمل العد: ${_countLine()}\n'
              '$xlsxLine\n'
              '${imageChoices.isNotEmpty
                  ? '• ⏸️ الـ PDF مستني اختيار صورة ${imageChoices.length} باتش: الأصل أو سكنر يدوي. آخر ملف ناجح محفوظ ولم يتم تحديثه.'
                  : holdPdf
                  ? '• ⏸️ الـ PDF لسه ما اتعملش.'
                  : '• ملف PDF جاهز بالاسم النهائي، من غير أرقام إصدارات.'}${[pdfOutFile.path, ...extraPdfPaths].any((p) => pdfCleanupWarnings[p]?.isNotEmpty ?? false) ? '\n• بعض النسخ القديمة تعذّر حذفها. اقفلها وأعد الفحص لتنظيفها.' : ''}$holdLine' +
          (extraPdfPaths.isEmpty
              ? ''
              : '\n• فيه إيصالات بتواريخ تانية (${otherByDate.keys.join(' ، ')}): اتعمل لها PDF منفصل لكل يوم، ومش داخلة في إجماليات يوم $reportDate.') +
          (sourceNote.isEmpty ? '' : '\n$sourceNote'),
    );
  }

  // مبلغ السيستم الخاص بترمنل الباتش ده (أحدث صورة لنفس الترمنل وتاريخ الباتش)
  SysTotal? _sysOf(ReceiptItem r) {
    final tid = r.tid ?? r.origTid;
    if (tid == null) return null;
    final d = r.date ?? r.dateMain;
    SysTotal? best;
    for (final s in sysReads) {
      if (s.tid != tid) continue;
      if (d != null && s.date != null && s.date != d) continue;
      if (best == null || s.printed.compareTo(best.printed) > 0) best = s;
    }
    return best;
  }

  Future<void> editSysTotal(SysTotal sy) async {
    // v115: بتسحب يمين/شمال بين صور السيستم بنفس ترتيب القايمة اللي ظاهرة (زي مراجعة الباتشات)
    var list = _sysVisible();
    var at = list.indexOf(sy);
    if (at < 0) {
      list = List<SysTotal>.from(sysReads);
      at = list.indexOf(sy);
    }
    if (at < 0) {
      list = [sy];
      at = 0;
    }
    final snap = {for (final x in list) x: [x.txn, x.txnAll]};
    SysTotal? asBatch; // v109
    final changed = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => SysReviewPager(
          items: list,
          initialIndex: at,
          allItems: processedItems,
          onAsBatch: (x) => asBatch = x,
        ),
      ),
    );
    // إعادة القراءة بتحدّث الأعداد على طول، فنحفظها حتى لو خرجت من غير "حفظ"
    final cntChanged = list.any(
      (x) => x.txn != snap[x]![0] || x.txnAll != snap[x]![1],
    );
    if (changed == true || cntChanged) {
      _saveClosing(force: true);
      await _refresh();
    } else if (mounted) {
      setState(() {});
    }
    final ab = asBatch;
    if (ab != null && mounted) {
      final k = sysSourceKey(ab);
      final cur = sysReads.contains(ab)
          ? ab
          : sysReads.firstWhere(
              (x) => k != null && x.srcKey == k,
              orElse: () => ab,
            );
      await markSystemAsBatch(cur);
    }
  }

  // تقرير التقفيل: مبالغ السيستم + الماكينات الناقصة + كل الملاحظات + الإيصالات اللي محتاجة مراجعة
  Future<void> openClosingReport() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ClosingReportPage(
          items: processedItems,
          sysReads: sysReads,
          missing: missingTerminals,
          warnings: List<String>.from(warnings),
          subtitleOf: subtitleOf,
          onOpen: editReceipt,
          onOpenSys: editSysTotal,
          onDayReport: makeDayDiffReport,
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  // فرق مبلغ السيستم عن مجموع باتشات نفس الماكينة (null = مفيش صورة سيستم). مقياس بس
  double? _sysDiffOf(ReceiptItem item) {
    if (item.ignoredDoc || item.userExcluded) return null;
    final sys = _sysOf(item);
    // v108: صورة سيستم مبلغها مش مقروء كانت بتوقّع صفحة التقفيل (شاشة رمادي)
    if (sys == null || sys.amount == null) return null;
    var tot = 0.0;
    for (final x in processedItems) {
      if (x.counts &&
          x.amount > 0 &&
          x.orderNum != null &&
          x.orderNum == item.orderNum)
        tot += x.amount;
    }
    return round2(tot - sys.amount!);
  }

  // شريط تنبيهات صغير (ناقص / ملاحظات): التفاصيل في زر التقرير
  List<ReceiptItem> _visibleItems(bool reviewOnlyEff) {
    var l = processedItems
        .where((e) => !reviewOnlyEff || e.needsReview)
        .toList();
    final q = _q.trim().toLowerCase();
    if (q.isNotEmpty) {
      l = l
          .where(
            (e) => [
              e.unitName ?? '',
              '${e.orderNum ?? ''}',
              e.tid ?? '',
              e.amount.toStringAsFixed(2),
              baseName(e.path),
            ].any((t) => t.toLowerCase().contains(q)),
          )
          .toList();
    }
    switch (_sort) {
      case 1:
        _stableSort<ReceiptItem>(
          l,
          (a, b) => (a.orderNum ?? 999).compareTo(b.orderNum ?? 999),
        );
        break;
      case 2:
        _stableSort<ReceiptItem>(
          l,
          (a, b) => (b.needsReview ? 1 : 0).compareTo(a.needsReview ? 1 : 0),
        );
        break;
      case 3:
        _stableSort<ReceiptItem>(l, (a, b) => b.amount.compareTo(a.amount));
        break;
    }
    return l;
  }

  final ValueNotifier<int> _sysTick = ValueNotifier<int>(0);

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    _sysTick.value++;
  }

  // مفتاح صغير من غير أي كلمة: مقفول = الباتشات، مفتوح = صور السيستم
  // v115: بيقلب نفس صفحة التقفيل (قلب كارت) بدل ما يفتح صفحة منفصلة
  Widget _sysSwitch(bool on) => Padding(
    padding: const EdgeInsets.only(top: 2),
    child: Transform.scale(
      scale: 0.7,
      child: Switch(
        key: ValueKey(on ? 'pos2-sys-switch-on' : 'pos2-sys-switch-off'),
        value: on,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        onChanged: (v) => setState(() => sysFlip = v),
      ),
    ),
  );

  // صف الشريط + السويتش: السويتش دايماً على الشمال الفعلي من الشريط (بغض النظر عن اتجاه اللغة)
  Widget _sysStripRow(Widget strip, bool on) => Row(
    textDirection: TextDirection.ltr,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      _sysSwitch(on),
      Expanded(
        child: Directionality(
          textDirection: Directionality.of(context),
          child: strip,
        ),
      ),
    ],
  );

  // v101: الكارت اتوافق عليه (علامة ✓ الخضرا = مبقاش محتاج مراجعة)؟ null = الكارت مش موجود في النتايج دلوقتي
  bool? _cardOkForBell(String key) {
    if (key.startsWith('sys:')) {
      final f = key.substring(4);
      for (final s in sysReads) {
        if (s.file == f) return !_sysNeedsReview(s);
      }
      return null;
    }
    for (final it in processedItems) {
      if (it.key == key) return !it.needsReview;
    }
    return null;
  }

  bool _bellPending = false;
  void _bellReconcileHome() {
    if (busy || _bellPending) return; // أثناء الفحص النتايج لسه بتتبني
    _bellPending = true;
    // بعد ما الشاشة تخلص رسم (مينفعش نغيّر العداد في نص البناء)
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _bellPending = false;
      if (!mounted || busy) return;
      bellReconcile('home', _cardOkForBell);
    });
  }

  // ✓ على كارت سيستم: تأكيد مراجعة بس (مبيمسحش فرق المبلغ/العدد). ناقص ترمنل/مبلغ: يفتح التعديل
  Future<void> _sysConfirm(SysTotal s) async {
    if (s.tid == null || s.amount == null) {
      await editSysTotal(s);
      return;
    }
    final m = _sysReviewMsg(s);
    if (m == null) return;
    s.reviewedMsg = m;
    saveSysFix(s);
    _saveClosing(force: true);
    setState(() {});
  }

  // مجموع الباتشات المحسوبة لماكينة معينة (null لو مفيش)
  double? _batchTotalFor(int? n) {
    if (n == null) return null;
    var t = 0.0;
    var any = false;
    for (final x in processedItems) {
      if (x.counts && x.amount > 0 && x.orderNum == n) {
        t += x.amount;
        any = true;
      }
    }
    return any ? round2(t) : null;
  }

  int? _batchTxnFor(int? n) {
    if (n == null) return null;
    var t = 0;
    var any = false;
    for (final x in processedItems) {
      if (!x.counts || x.orderNum != n) continue;
      if (x.txn == null) return null;
      t += x.txn!;
      any = true;
    }
    return any ? t : null;
  }

  // مشكلة رقمية لسه موجودة: فرق مبلغ عن الباتش، أو عدد معاملات مختلف، أو أعداد متناقضة
  bool _sysNumIssue(SysTotal s) {
    if (s.manualTotal == null && s.txnAll != null && s.txn == null) return true;
    final n = s.tid != null ? terminals[s.tid]?.orderNum : null;
    final bt = _batchTotalFor(n);
    if (bt != null && s.amount != null && round2(bt - s.amount!) != 0) {
      return true;
    }
    final cnt = sysCountOf(s), bx = _batchTxnFor(n);
    return cnt != null && bx != null && bx != cnt;
  }

  // محتاج انتباه في صفحة السيستم: مراجعة ماكينة/بيانات ناقصة أو مشكلة رقمية (✓ مبتخفيش الرقمية)
  bool _sysAttention(SysTotal s) => _sysNeedsReview(s) || _sysNumIssue(s);

  // ماكينات من غير صورة سيستم (من غير الاحتياطي والمتجاهل)
  List<int> _missingSystem() {
    final have = <int>{};
    for (final s in sysReads) {
      final n = s.tid != null ? terminals[s.tid]?.orderNum : null;
      if (n != null) have.add(n);
    }
    final ign = loadIgnoredMachines();
    return [
      for (var i = 1; i <= machineCount; i++)
        if (numToTid[i] != null &&
            !(terminals[numToTid[i]]?.spare ?? true) &&
            !have.contains(i) &&
            !ign.contains(i))
          i,
    ];
  }

  Widget _sysPageCard(SysTotal s) {
    final t = s.tid != null ? terminals[s.tid] : null;
    final n = t?.orderNum;
    final nm = t != null
        ? machineLabel(t.orderNum, t.unitName)
        : (s.tid != null ? 'ترمنل ${s.tid}' : s.file);
    final bad = _sysAttention(s);
    final numIssue = _sysNumIssue(s);
    final imgPath = _sysImagePath(s);
    final cnt = sysCountOf(s);
    final bt = _batchTotalFor(n);
    final bx = _batchTxnFor(n);
    final cs = Theme.of(context).colorScheme;
    Widget? matchLine;
    if (s.amount != null && n != null) {
      if (bt == null) {
        matchLine = _flagChip(context, 'مفيش باتش للمقارنة', kReviewTone);
      } else {
        final d = round2(bt - s.amount!);
        matchLine = d == 0
            ? _flagChip(context, 'الباتش: ${_fmtMoney(bt)} ✓ مطابق', kOk)
            : _flagChip(
                context,
                'الباتش: ${_fmtMoney(bt)} | الباتش ${d > 0 ? 'أكبر' : 'أقل'} من السيستم بـ ${_fmtMoney(d.abs())} ج.م',
                kErr,
              );
      }
    }
    final txnNote = (cnt != null && bx != null && bx != cnt)
        ? _flagChip(context, 'معاملات الباتش $bx والسيستم $cnt', kErr)
        : null;
    final reviewMsg = _sysReviewMsg(s);
    final card = Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: numIssue
              ? _tintBorder(context, kErr)
              : (bad ? kReviewTone : cs.outlineVariant),
          width: bad ? 1.5 : 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        onTap: () => editSysTotal(s),
        leading: GestureDetector(
          onTap: imgPath != null ? () => _openSysImage(context, imgPath) : null,
          child: imgPath != null
              ? ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: Image.file(
                    File(imgPath),
                    width: 48,
                    height: 48,
                    cacheWidth: 144,
                    fit: BoxFit.cover,
                  ),
                )
              : const Icon(Icons.desktop_windows_outlined, size: 32),
        ),
        title: w.Text(nm, style: const TextStyle(fontWeight: FontWeight.bold)),
        subtitle: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            w.Text(
              s.amount != null
                  ? '${_fmtMoney(s.amount!)} ج.م'
                  : '⚠️ المبلغ غير مقروء',
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: kFsMd),
            ),
            w.Text(
              'TID: ${s.tid ?? 'غير مقروء'} | المعاملات: ${cnt ?? 'غير محسوبة'}',
              style: const TextStyle(fontSize: kFsSm),
            ),
            if (matchLine != null)
              Padding(padding: const EdgeInsets.only(top: 3), child: matchLine),
            if (txnNote != null)
              Padding(padding: const EdgeInsets.only(top: 3), child: txnNote),
            if (reviewMsg != null)
              w.Text(
                '⚠️ $reviewMsg${s.reviewedMsg == reviewMsg ? ' (اتراجع ✓)' : ''}',
                style: const TextStyle(fontSize: kFsSm),
              ),
          ],
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              !bad
                  ? Icons.check_circle
                  : (numIssue ? Icons.error_outline : Icons.warning_amber),
              color: !bad
                  ? _tone(context, kOk)
                  : (numIssue
                        ? _tintBorder(context, kErr)
                        : _tintBorder(context, kReviewTone)),
            ),
            PopupMenuButton<String>(
              onSelected: (v) {
                if (v == 'edit') editSysTotal(s);
                if (v == 'open' && imgPath != null) _openSysImage(context, imgPath);
                if (v == 'share' && imgPath != null) {
                  Share.shareXFiles([XFile(imgPath)], text: nm);
                }
                if (v == 'asBatch') markSystemAsBatch(s);
              },
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'edit', child: w.Text('تعديل')),
                if (imgPath != null)
                  const PopupMenuItem(value: 'open', child: w.Text('فتح الصورة')),
                if (imgPath != null)
                  const PopupMenuItem(value: 'share', child: w.Text('إرسال الصورة')),
                if (imgPath != null)
                  PopupMenuItem(
                    value: 'asBatch',
                    enabled: !busy,
                    child: const w.Text('دي صورة باتش'),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
    return Dismissible(
      key: ObjectKey(s),
      direction: DismissDirection.horizontal,
      confirmDismiss: (dir) async {
        HapticFeedback.lightImpact();
        // بعد ما السحب يخلص (مش جوه الـ Dismissible) علشان إعادة البناء متحصلش في نص الحركة
        Future<void>.delayed(const Duration(milliseconds: 220), () {
          if (!mounted) return;
          if (dir == DismissDirection.startToEnd) {
            _sysConfirm(s);
          } else {
            editSysTotal(s); // ✗ بيفتح التعديل: مفيش استبعاد لصورة سيستم
          }
        });
        return false;
      },
      background: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        color: _tintBg(context, kOk, strong: true),
        alignment: AlignmentDirectional.centerStart,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: const w.Text('راجعته ✓', style: TextStyle(fontWeight: FontWeight.bold)),
      ),
      secondaryBackground: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        color: _tintBg(context, kErr, strong: true),
        alignment: AlignmentDirectional.centerEnd,
        padding: const EdgeInsets.symmetric(horizontal: 20),
        child: const w.Text('تعديل ✗', style: TextStyle(fontWeight: FontWeight.bold)),
      ),
      child: card,
    );
  }

  // v115: صور السيستم اللي ظاهرة بنفس الفلتر/البحث/الترتيب (علشان السحب في المراجعة يمشي بنفس الترتيب)
  List<SysTotal> _sysVisible() {
    final all = List<SysTotal>.from(sysReads);
    var vis = all.where((s) => !_sysReviewOnly || _sysAttention(s)).toList();
    final q = _sysQ.trim().toLowerCase();
    if (q.isNotEmpty) {
      vis = vis.where((s) {
        final t = s.tid != null ? terminals[s.tid] : null;
        final label = t != null ? machineLabel(t.orderNum, t.unitName) : '';
        return '$label ${s.tid ?? ''} ${s.file} ${s.amount ?? ''}'
            .toLowerCase()
            .contains(q);
      }).toList();
    }
    int numOf(SysTotal s) =>
        (s.tid != null ? terminals[s.tid]?.orderNum : null) ?? 9999;
    if (_sysSort == 1) {
      vis.sort((a, b) => numOf(a).compareTo(numOf(b)));
    } else if (_sysSort == 2) {
      vis.sort(
        (a, b) => (_sysAttention(b) ? 1 : 0).compareTo(_sysAttention(a) ? 1 : 0),
      );
    } else if (_sysSort == 3) {
      vis.sort((a, b) => (b.amount ?? 0).compareTo(a.amount ?? 0));
    }
    return vis;
  }

  Widget _sysPageBody() {
    final all = List<SysTotal>.from(sysReads);
    final reviewCnt = all.where(_sysAttention).length;
    final vis = _sysVisible();
    final miss = _missingSystem();
    return ListView(
      key: const PageStorageKey('pos2-sys-list'),
      primary: false,
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
      children: [
        _filterRowCompact(
          _sysReviewOnly,
          all.length,
          reviewCnt,
          (v) => setState(() => _sysReviewOnly = v),
        ),
        _listTools(
          context,
          remaining: reviewCnt,
          total: all.length,
          controller: _sysSearchCtl,
          onQuery: (v) => setState(() => _sysQ = v),
          sort: _sysSort,
          sortLabels: const [
            'الترتيب الأصلي',
            'رقم الماكينة',
            'المراجعة أولاً',
            'المبلغ الأكبر',
          ],
          onSort: (v) => setState(() => _sysSort = v),
        ),
        _sysStripRow(
          miss.isEmpty
              ? const SizedBox.shrink()
              : Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: _flagChip(
                        context,
                        '⚠️ ماكينات من غير صورة سيستم (${miss.length}): '
                        '${miss.map((n) {
                          final t = numToTid[n] != null ? terminals[numToTid[n]] : null;
                          return t != null ? '$n ${t.unitName}' : '$n';
                        }).join(' ، ')}',
                        kReviewTone,
                      ),
                    ),
          true,
        ),
        const SizedBox(height: 10),
        if (all.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: w.Text('مفيش صور سيستم لسه. اضغط "فحص التقفيل".')),
          )
        else if (vis.isEmpty)
          const Padding(
            padding: EdgeInsets.all(24),
            child: Center(child: w.Text('مفيش نتايج.')),
          ),
        for (final s in vis) _sysPageCard(s),
      ],
    );
  }

  Widget _alertStrip() {
    final nm = missingTerminals.length, nw = warnings.length;
    if (nm == 0 && nw == 0) return const SizedBox.shrink();
    Widget chip(String label, MaterialColor c) => ActionChip(
      label: w.Text(
        label,
        style: TextStyle(fontSize: kFsSm, color: _tintFg(context, c)),
      ),
      backgroundColor: _tintBg(context, c, soft: true),
      side: BorderSide(color: _tintBorder(context, c)),
      visualDensity: const VisualDensity(horizontal: -3, vertical: -3),
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      onPressed: openClosingReport,
    );
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          if (nm > 0)
            InkWell(
              onTap: openClosingReport,
              borderRadius: BorderRadius.circular(12),
              child: _flagChip(
                context,
                '⚠️ ${_l(context, 'ماكينات ناقصة', 'Missing machines')} ($nm): '
                '${missingTerminals.map((n) {
                  final t = numToTid[n] != null ? terminals[numToTid[n]] : null;
                  return t != null ? '$n ${t.unitName}' : '$n';
                }).join(' ، ')}',
                kWarn,
              ),
            ),
          if (nw > 0)
            chip(_l(context, '📝 ملاحظات $nw', '📝 Notes $nw'), kReviewTone),
        ],
      ),
    );
  }

  // السطر التحتاني للكارت من غير المبلغ (المبلغ بيتعرض كبير لوحده)
  // التحذيرات كشارات صغيرة ملونة بدل سطور نص طويلة (التفاصيل الكاملة في شاشة التقرير)
  Widget _warnChips(ReceiptItem item) {
    final chips = <Widget>[];
    void add(String t, MaterialColor c) => chips.add(_flagChip(context, t, c));
    if (item.reprintSummary) add('🚨 REPRINT / SUMMARY', kErr);
    if (item.missingBatchClosed && !item.reprintSummary && !item.ignoredDoc)
      add('⚠️ BATCH CLOSED ناقص', kReviewTone);
    if (item.ignoredDoc) add('📄 مستند متجاهل - راجعه', Colors.grey);
    if (item.dupSuspect) {
      add(
        '⚠️ مشكوك مكرر${item.dupOf != null ? ' (ماكينة ${item.dupOf})' : ''}',
        kReviewTone,
      );
    } else if (item.userExcluded) {
      add('🚫 مستبعد (مكرر)', Colors.grey);
    }
    if (item.alt != null)
      add('⚠️ قراءة تانية: ${item.alt!.toStringAsFixed(2)}', kWarn);
    if (item.dateOdd)
      add('📅 تاريخ ${item.date} (الأغلب ${item.dateMain})', kWarn);
    if (!item.ignoredDoc &&
        !item.userExcluded &&
        !item.dupSuspect &&
        item.weakId &&
        item.row != null) {
      add('❓ ماكينة تلقائية - اتأكد', kInfo);
    }
    if (item.unusual != null) add('📊 ${item.unusual}', kInfo);
    if (chips.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Wrap(spacing: 6, runSpacing: 4, children: chips),
    );
  }

  // سطر المبلغ + سطر صغير (TID / المعاملات / مطابقة السيستم) + شارات للمشاكل بس.
  // الفرق مع السيستم بيتكتب بالمبلغ (زيادة / ناقص) بدل علامة تحذير من غير شرح.
  Widget _receiptSubtitle(ReceiptItem item) {
    final cs = Theme.of(context).colorScheme;
    final small = TextStyle(fontSize: kFsXs, color: cs.onSurfaceVariant);
    final sfx = item.suffix != null ? ' (باتش ${item.suffix})' : '';
    final parts = <String>['TID: ${item.tid ?? 'غير محدد'}$sfx'];
    if (item.txn != null)
      parts.add('${_l(context, 'المعاملات', 'Txns')}: ${item.txn}');
    final sl = _sysLineOf(item);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (!item.ignoredDoc && item.amount > 0)
          w.Text(
            '${item.amount.toStringAsFixed(2)} ج.م',
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: kFsMd),
          ),
        w.Text(
          parts.join(' | '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: small,
        ),
        if (item.batches.length > 1)
          w.Text(
            '= ${item.batches.map((b) => b.toStringAsFixed(2)).join(' + ')}',
            style: small,
          ),
        if (item.multiNote != null)
          w.Text('🧾 ${item.multiNote}', style: small),
        // سطر السيستم كامل (المبلغ + مطابق/الفرق) من غير قطع
        if (sl != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: InkWell(
              borderRadius: BorderRadius.circular(12),
              onTap: sl.sys != null
                  ? () => editSysTotal(sl.sys!)
                  : (sl.imagePath == null
                        ? null
                        : () => _openSysImage(context, sl.imagePath!)),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: _flagChip(
                      context,
                      sl.text,
                      sl.ok ? kOk : kErr,
                    ),
                  ),
                  if (sl.imagePath != null) ...[
                    const SizedBox(width: 4),
                    Icon(
                      Icons.image_outlined,
                      size: 18,
                      color: cs.onSurfaceVariant,
                    ),
                  ],
                ],
              ),
            ),
          ),
        _warnChips(item),
      ],
    );
  }

  // سطر السيستم للماكينة: المبلغ + مطابق أو الفرق (null = مفيش صورة سيستم)
  SysLine? _sysLineOf(ReceiptItem item) {
    if (item.ignoredDoc || item.userExcluded) return null;
    final sys = _sysOf(item);
    final diff = _sysDiffOf(item);
    if (sys == null) return null;
    if (sys.amount == null || diff == null)
      return SysLine(
        'السيستم: المبلغ محتاج مراجعة',
        false,
        imagePath: _sysImagePath(sys),
        sys: sys,
      );
    final head =
        '🖥️ ${_l(context, 'السيستم', 'System')}: ${_fmtMoney(sys.amount!)} ج.م';
    final img = _sysImagePath(sys);
    if (diff == 0)
      return SysLine(
        '$head ✓ ${_l(context, 'مطابق', 'Matches')}',
        true,
        imagePath: img,
        sys: sys,
      );
    return SysLine(
      '$head | ${_l(context, 'فرق', 'Gap')}: '
      '${diff > 0 ? _l(context, 'زيادة', 'Extra') : _l(context, 'ناقص', 'Missing')} '
      '${diff.abs().toStringAsFixed(2)} ج.م',
      false,
      imagePath: img,
      sys: sys,
    );
  }

  String subtitleOf(ReceiptItem item, {bool flags = true}) {
    final sfx = item.suffix != null ? ' (باتش ${item.suffix})' : '';
    final bt =
        (item.batches.length > 1
            ? '\n= ${item.batches.map((b) => b.toStringAsFixed(2)).join(' + ')}'
            : '') +
        (item.multiNote != null ? '\n🧾 ${item.multiNote}' : '');
    final alt = item.alt != null
        ? '\n⚠️ قراءة تانية: ${item.alt!.toStringAsFixed(2)}'
        : '';
    final txnStr = item.txn != null ? ' | المعاملات: ${item.txn}' : '';
    final extra = StringBuffer();
    if (item.reprintSummary) {
      extra.write(
        '\n🚨 تحذير شديد: الإيصال ده REPRINT أو SUMMARY (ممكن يكون مكرر)!',
      );
    } else if (item.missingBatchClosed && !item.ignoredDoc) {
      extra.write('\n⚠️ مش مكتوب فيه BATCH CLOSED SUCCESSFULLY - اتأكد منه');
    }
    if (item.ignoredDoc) {
      extra.write('\n📄 اتجاهلته: شكله إيصال دفع/مستند مش باتش - راجعه');
    }
    if (item.dateOdd) {
      extra.write('\n📅 تاريخه ${item.date} والأغلب ${item.dateMain}');
    }
    if (!item.ignoredDoc &&
        !item.userExcluded &&
        !item.dupSuspect &&
        item.weakId &&
        item.row != null) {
      extra.write('\n❓ الماكينة/الوحدة اتحددت تلقائياً - اتأكد');
    }
    var sysStr = '';
    final sys = (item.ignoredDoc || item.userExcluded) ? null : _sysOf(item);
    if (sys != null && sys.amount == null) {
      sysStr = '\n🖥️ السيستم: المبلغ محتاج مراجعة';
    } else if (sys != null) {
      var tot = 0.0;
      var n = 0;
      for (final x in processedItems) {
        if (x.counts &&
            x.amount > 0 &&
            x.orderNum != null &&
            x.orderNum == item.orderNum) {
          tot += x.amount;
          n++;
        }
      }
      final diff = round2(tot - sys.amount!);
      final multi = n > 1 ? ' (مجموع $n باتشات)' : '';
      final res = diff == 0
          ? '✅ مطابق$multi'
          : '⚠️ فرق ${diff > 0 ? '+' : ''}${diff.toStringAsFixed(2)}$multi';
      sysStr = '\n🖥️ السيستم: ${_fmtMoney(sys.amount!)} ج.م | $res';
    }
    final unu = item.unusual != null ? '\n📊 ${item.unusual}' : '';
    final dup = item.dupSuspect
        ? '\n⚠️ مشكوك إنه مكرر (نفس مبلغ ماكينة ${item.dupOf ?? ''}) - مش محسوب لحد ما تراجعه'
        : item.userExcluded
        ? '\n🚫 مستبعد (مكرر)'
        : '';
    return 'TID: ${item.tid ?? 'غير محدد'}$sfx | المبلغ: ${item.amount.toStringAsFixed(2)} ج.م$txnStr$bt$sysStr${flags ? '$alt$dup$unu$extra' : ''}';
  }

  void writeReport(String date) {
    try {
      _logSysFixes(reconcileSysTids(sysReads, batchAmtByTidOf(processedItems)));
      final line = '=' * 50;
      final sb = StringBuffer('تقرير المراجعة - $date\n$line\n');
      var total = 0.0;
      for (final r in processedItems) {
        final flags = <String>[];
        if (r.dupSuspect) flags.add('مشكوك إنه مكرر - مش محسوب لحد ما تراجعه');
        if (r.userExcluded) flags.add('مستبعد');
        if (r.ignoredDoc) flags.add('صورة متجاهلة - محتاجة قرار');
        if (r.dateOdd) flags.add('تاريخ مختلف ${r.date}');
        if (r.unusual != null) flags.add('إجمالي بعيد عن المعتاد');
        if (r.amount <= 0) flags.add('المبلغ غير مقروء');
        if (r.row == null) flags.add('الوحدة غير معروفة');
        if (!r.ok && r.amount > 0) flags.add('المبلغ يحتاج مراجعة');
        if (r.how == 'auto-number' ||
            r.how == 'conflict' ||
            r.how == 'extra-batch') {
          flags.add('رقم الماكينة: ${r.how}');
        }
        if (r.batches.length > 1) flags.add('${r.batches.length} باتشات');
        if (r.multiNote != null) flags.add(r.multiNote!);
        if (r.nearNote != null) flags.add(r.nearNote!);
        if (r.alt != null)
          flags.add('قراءة تانية: ${r.alt!.toStringAsFixed(2)}');
        if (r.reprintSummary) flags.add('تحذير: REPRINT أو SUMMARY');
        if (r.missingBatchClosed) flags.add('غير مكتوب BATCH CLOSED');
        // مقارنة بالسيستم: أي فرق في المبلغ (ولو قرش) أو في عدد المعاملات لازم يظهر، مش ✓
        final sy0 = (r.ignoredDoc || r.userExcluded) ? null : _sysOf(r);
        if (sy0 != null) {
          if (sy0.tidFixFrom != null) {
            flags.add(
              'ترمنل صورة السيستم اتقرا ${sy0.tidFixFrom} واتصحح ${sy0.unitCode != null ? 'بكود الوحدة' : 'بالمبلغ'}',
            );
          }
          if (sy0.amount == null) {
            flags.add('مبلغ السيستم محتاج مراجعة');
          } else {
            final dA = _sysDiffOf(r);
            if (dA != null && dA != 0) {
              flags.add(
                '${dA.abs() < 1 ? 'فرق قروش عن السيستم — راجع' : 'فرق عن السيستم'}: '
                '${dA > 0 ? '+' : ''}${dA.toStringAsFixed(2)}',
              );
            }
          }
          if (sysCountOf(sy0) != null && r.orderNum != null) {
            var tx = 0;
            var txOk = true;
            for (final x in processedItems) {
              if (!x.counts || x.orderNum != r.orderNum) continue;
              if (x.txn == null) {
                txOk = false;
                break;
              }
              tx += x.txn!;
            }
            if (txOk && tx != sysCountOf(sy0)) {
              flags.add('معاملات الباتش $tx والسيستم ${sysCountOf(sy0)}');
            }
          }
        }
        if (r.amount > 0 && r.row != null && r.counts) total += r.amount;
        final mark = flags.isEmpty ? '✓' : '⚠️';
        final extra = flags.isEmpty ? '' : '   [${flags.join(' | ')}]';
        final txnStr = r.txn != null ? ' | معاملات: ${r.txn}' : '';
        final sy = (r.ignoredDoc || r.userExcluded) ? null : _sysOf(r);
        final sysTxt = sy != null
            ? ' | السيستم: ${sy.amount == null ? '؟' : _fmtMoney(sy.amount!)}'
            : '';
        sb.writeln(
          '$mark ${baseName(r.path)}  ${r.unitName ?? '??'}  '
          '${r.amount.toStringAsFixed(2)}$txnStr$sysTxt$extra',
        );
      }
      sb.writeln(line);
      sb.writeln('الإجمالي العام: ${total.toStringAsFixed(2)} ج.م');
      if (missingTerminals.isNotEmpty) {
        sb.writeln('ماكينات ناقصة: ${missingTerminals.join(' ، ')}');
      }
      for (final w in warnings) {
        sb.writeln('- $w');
      }
      File('$outputDir/review_report.txt')
        ..createSync(recursive: true)
        ..writeAsStringSync(sb.toString());
    } catch (_) {}
  }

  // lite = الفحص الخفيف: نفس خطوات فحص التقفيل بالظبط (قراءة + تكرار + ترقيم + تسمية + مراجعة)
  // لكن من غير بناء الإكسيل والـ PDF، ومن غير طلب أذونات ولا إبقاء الشاشة شغالة
  Future<void> runFullPipeline({
    List<String>? manualPaths,
    bool auto = false,
    bool lite = false,
  }) async {
    _fullRunning = true;
    if (!lite) await waitQuickIdle(); // لو الفحص الخفيف شغال نستناه يخلص
    if (!lite && !auto && !chainRunning) {
      try {
        await Permission.notification.request();
      } catch (_) {}
      await askBatteryExempt();
    }
    if (!lite) {
      try {
        await _chan.invokeMethod('startKeepAlive', {
          'title': 'A2R POS',
          'text': 'جاري فحص الإيصالات...',
        });
      } catch (_) {}
      try {
        await _chan.invokeMethod('keepScreenOn', {'on': true});
      } catch (_) {}
    }
    final sw = Stopwatch()..start();
    final logKind = auto ? 'auto' : (chainRunning ? 'chain' : 'manual');
    Object? runErr;
    if (!lite) {
      logScan(
        tab: 'home',
        title: '▶ بدأ فحص التقفيل',
        text: manualPaths != null
            ? 'صور محددة يدوياً (${manualPaths.length})'
            : (chainRunning ? 'ضمن الفحص الشامل' : ''),
        kind: logKind,
      );
    }
    try {
      await _runPipelineInner(manualPaths: manualPaths, lite: lite);
    } catch (e) {
      runErr = e;
      rethrow;
    } finally {
      _fullRunning = false;
      sw.stop();
      if (!lite) {
        try {
          final rvL = processedItems.where((e) => e.needsReview).toList();
          final wl = <String>[
            for (final x in warnings.take(10)) '• $x',
            if (warnings.length > 10)
              '• ... و${warnings.length - 10} ملاحظة تانية',
          ];
          if (runErr != null) {
            logScan(
              tab: 'home',
              title: '⚠️ فحص التقفيل وقف بخطأ',
              text: runErr.toString().split('\n').first,
              bad: true,
              kind: logKind,
            );
          } else if (status.startsWith('اتوقف')) {
            logScan(
              tab: 'home',
              title: '⏹ اتوقف فحص التقفيل',
              text: '⏱ ${fmtElapsed(sw.elapsed)}',
              kind: logKind,
            );
          } else {
            final bad = rvL.isNotEmpty || missingTerminals.isNotEmpty;
            logScan(
              tab: 'home',
              title: '${bad ? '⚠️' : '✅'} انتهى فحص التقفيل',
              text: [
                '${processedItems.length} إيصال/صورة${rvL.isNotEmpty ? ' • ${rvL.length} للمراجعة' : ''}'
                    '${missingTerminals.isNotEmpty ? ' • ناقص ${missingTerminals.length} ماكينة' : ''}'
                    ' • ⏱ ${fmtElapsed(sw.elapsed)}',
                ...wl,
              ].join('\n'),
              bad: bad,
              kind: logKind,
            );
            for (final it in processedItems) {
              final ln = _liteLine(it);
              if (ln == null) continue;
              logScan(
                tab: 'home',
                title: ln,
                bad: ln.startsWith('⚠️'),
                kind: logKind,
                openKey: it.key,
              );
            }
            for (final sy in sysReads) {
              final ln = _sysLiteLine(sy);
              logScan(
                tab: 'home',
                title: ln,
                bad: ln.startsWith('⚠️'),
                kind: logKind,
                openKey: 'sys:${sy.file}',
              );
            }
          }
        } catch (_) {}
      }

      if (autoScan) {
        await _watchService(true); // نفضل شغالين نراقب الإيصالات الجديدة
      } else if (!chainRunning) {
        await stopKeepAliveSafe(); // ما نقفلش الخدمة لو تاب تاني فيه فحص تلقائي
      }
      if (!lite && !chainRunning) {
        try {
          await _chan.invokeMethod('keepScreenOn', {'on': false});
        } catch (_) {}
      }
      if (mounted && _isFinalScanStatus(status)) {
        setState(
          () => status = '$status\n⏱ الوقت المستغرق: ${fmtElapsed(sw.elapsed)}',
        );
      }
      if (!lite && !chainRunning) {
        final rv =
            processedItems.where((e) => e.needsReview).length +
            sysReads.where(_sysNeedsReview).length;
        final txt =
            'تم فحص ${processedItems.length} إيصال'
            '${missingTerminals.isNotEmpty ? ' - ناقص ${missingTerminals.length} ماكينة' : ''}'
            '${rv > 0 ? ' - $rv للمراجعة' : ''}'
            ' - ⏱ ${fmtElapsed(sw.elapsed)}';
        try {
          await _chan.invokeMethod('notify', {
            'title': tr('A2R POS - انتهى الفحص'),
            'text': tr(txt),
          });
        } catch (_) {}
      }
    }
  }

  Future<void> _runPipelineInner({
    List<String>? manualPaths,
    bool lite = false,
  }) async {
    final granted = lite
        ? await Permission.manageExternalStorage.isGranted
        : (await Permission.manageExternalStorage.request()).isGranted;
    if (!granted) {
      setState(() => status = 'يجب منح إذن الوصول إلى جميع الملفات للمتابعة.');
      return;
    }
    await prepareDefaultFiles();

    await loadScanCache();
    final previousReceipts = manualPaths == null
        ? <ReceiptItem>[]
        : List<ReceiptItem>.from(processedItems);
    final previousSystems = manualPaths == null
        ? <SysTotal>[]
        : List<SysTotal>.from(sysReads);
    final oldFixes = loadFixes();
    // v106: اللي اتنقل من ⋮ الكارت (سيستم ↔ باتش) ميرجعش مرتين
    previousReceipts.removeWhere(
      (it) => kindOverrideOf(oldFixes, it.key) == 'sys',
    );
    previousSystems.removeWhere((s) {
      final k = sysSourceKey(s);
      return k != null && kindOverrideOf(oldFixes, k) == 'batch';
    });
    for (final it in processedItems) {
      if (it.how == 'manual' || oldFixes.containsKey(it.key)) saveFix(it);
    }
    setState(() {
      busy = true;
      stopReq = false;
      progress = 0;
      processedItems.clear();
      sysReads.clear();
      missingTerminals.clear();
      warnings.clear();
      excludedPay.clear();
      status = 'جاري البحث عن مجلدات الصور...';
    });

    final dirs = customDir != null
        ? [Directory(customDir!)]
        : findWhatsAppImageDirs();
    if (manualPaths != null) dirs.clear();

    final now = DateTime.now();
    final cutoff = days < 0
        ? DateTime(2000)
        : DateTime(now.year, now.month, now.day).subtract(Duration(days: days));
    final todo = <File>[];
    for (final d in dirs) {
      try {
        for (final e in d.listSync().whereType<File>()) {
          final lower = e.path.toLowerCase();
          if (!(lower.endsWith('.jpg') ||
              lower.endsWith('.jpeg') ||
              lower.endsWith('.png') ||
              lower.endsWith('.webp'))) {
            continue;
          }
          if (baseName(e.path).startsWith('.') ||
              baseName(e.path).startsWith('dup_'))
            continue;
          if (fileDate(e).isBefore(cutoff)) continue;
          todo.add(e);
        }
      } catch (_) {}
    }
    todo.sort((a, b) => baseName(a.path).compareTo(baseName(b.path)));
    sourceNote = '';
    if (manualPaths != null) {
      todo.addAll(manualPaths.map((p) => File(p)));
      sourceNote = '• المصدر: صور محددة يدوياً (${todo.length} صورة)';
    }

    // فولدر اخترته بإيدك (مش واتساب): أي ملف PDF جواه بيتفحص، بأي اسم وبأي تاريخ
    if (manualPaths == null && customDir != null && customDir != outputDir) {
      final cpdfs = <File>[];
      try {
        for (final e in Directory(customDir!).listSync().whereType<File>()) {
          final n = baseName(e.path);
          if (!n.startsWith('.') && n.toLowerCase().endsWith('.pdf'))
            cpdfs.add(e);
        }
      } catch (_) {}
      cpdfs.sort((a, b) => baseName(a.path).compareTo(baseName(b.path)));
      var pdfPages = 0;
      final used = <String>[];
      for (final pf in cpdfs) {
        if (stopReq) break;
        setState(() => status = 'بقرأ صفحات ملف PDF: ${baseName(pf.path)}...');
        final pages = await extractPdfPages(pf);
        if (pages.isEmpty) continue;
        todo.addAll(pages);
        pdfPages += pages.length;
        used.add(baseName(pf.path));
      }
      if (used.isNotEmpty) {
        sourceNote =
            '• المصدر: ملف PDF ${used.take(3).join(' ، ')}${used.length > 3 ? ' ...' : ''} ($pdfPages صفحة)';
      }
    }

    // مفيش صور؟ دوّر على PDF اسمه "الاسكندريه + تاريخ النهارده"
    if (todo.isEmpty) {
      setState(
        () => status =
            'مفيش صور. بدوّر على ملف PDF اسمه "الاسكندريه ${todayToken()}"...',
      );
      final searchDirs = <String>[];
      if (customDir != null) searchDirs.add(customDir!);
      for (final d in findWhatsAppImageDirs()) {
        final p = d.path;
        if (p.endsWith('WhatsApp Images')) {
          searchDirs.add(
            p.substring(0, p.length - 'WhatsApp Images'.length) +
                'WhatsApp Documents',
          );
        }
      }
      searchDirs.addAll([baseDir, '$root/Download', '$root/Documents']);
      final pdfs = findTodayAlexPdfs(searchDirs);
      if (pdfs.isNotEmpty) {
        final pages = await extractPdfPages(pdfs.first);
        if (pages.isNotEmpty) {
          todo.addAll(pages);
          sourceNote =
              '• المصدر: ملف PDF ${baseName(pdfs.first.path)} (${pages.length} صفحة)';
        }
      }
    }

    if (todo.isEmpty) {
      setState(() {
        busy = false;
        status = customDir != null
            ? 'مفيش صور (في الفترة المحددة) ولا ملفات PDF في المجلد المختار.'
            : (dirs.isEmpty
                      ? 'تعذر العثور على مجلد صور الواتساب تلقائياً.'
                      : 'لا توجد صور في مجلد الواتساب بالفترة المحددة.') +
                  '\nولا يوجد ملف PDF باسم "الاسكندريه ${todayToken()}".';
      });
      return;
    }

    // الفحص التلقائي الخفيف: الملفات دي هتتفحص هنا، فنعتبرها اتفحصت علشان ما يجيش عنها إشعار تاني
    try {
      final qk = <String, String>{};
      for (final f in todo.where((f) => dirs.any((d) => f.parent.path == d.path))) {
        qk[quickKeyOf(f)] = f.path;
      }
      // v107: الملفات الجديدة اللي الفحص ده بيقراها (علشان الفحص التلقائي يبعت نتيجتها هي كمان)
      final had = loadQuickSeen();
      quickNewInRunG = {
        for (final e in qk.entries)
          if (!had.contains(e.key)) e.key: e.value,
      };
      quickMarkSeen(qk.keys);
    } catch (_) {}

    // v101: لو «3 قرّايين» متفعّلة في الإعدادات، فحص التقفيل كمان بيقرا 3 صور مع بعض بدل 2
    // (نفس القراءة بالظبط لكل صورة، الفرق في عدد الصور اللي بتتقرا في نفس الوقت بس)
    final recognizers = List<TextRecognizer>.generate(
      _parWorkers,
      (_) => TextRecognizer(script: TextRecognitionScript.latin),
    );
    Directory(rawImagesDir).createSync(recursive: true);
    Directory(outputDir).createSync(recursive: true);
    _sysFixLogged.clear();
    try {
      File('$outputDir/ocr_debug.txt').writeAsStringSync(
        '# فحص التقفيل ${DateTime.now().toString().substring(0, 19)}\n'
        '# الصور اللي اتقرت قبل كده بتتاخد من الكاش ومش بتتقري تاني، فبيتكتبلها سطر (من الكاش) بس.\n'
        '# عدّ إيصالات الدفع بيتكتب في id_debug.txt مش هنا.\n\n',
      );
    } catch (_) {}
    final fixes = loadFixes();
    final rawReceipts = <ReceiptItem>[];
    final ignoredItems = <ReceiptItem>[];
    // تصحيح يدوي محفوظ من مرة سابقة (بيتطبق على القراءة الجديدة وعلى المحفوظة)

    // تسريع: نسخ/تصحيح صور الإيصالات المحفوظة في الكاش بيتجهز بالتوازي (3 مع بعض) قبل ما اللفة توصل لها
    final preFix = <String, Future<bool>>{};
    {
      var running = 0;
      final waiters = <Completer<void>>[];
      Future<bool> limited(Future<bool> Function() job) async {
        while (running >= 3) {
          final c = Completer<void>();
          waiters.add(c);
          await c.future;
        }
        running++;
        try {
          return await job();
        } catch (_) {
          return false;
        } finally {
          running--;
          if (waiters.isNotEmpty) waiters.removeAt(0).complete();
        }
      }

      final usedDst = <String>{};
      for (final f in todo) {
        try {
          final ck = '${baseName(f.path)}:${f.lengthSync()}';
          final c = _scanCache[ck];
          if (c is! Map ||
              c['v'] != _kScanVer ||
              c['k'] != 'receipt' ||
              c['rot'] is! int)
            continue;
          final ct = c['tid'];
          if (ct is String && !terminals.containsKey(ct)) continue;
          if (_cacheNeedsV101(c)) continue;
          final inRaw = f.path.startsWith('$rawImagesDir/');
          // v96: الصورة دي هتتقرا تاني (ممكن تطلع مش مستند) فمتتنسخش من دلوقتي
          if (ct == null &&
              ((c['amt'] as num?) ?? 0) <= 0 &&
              c['g96'] != true &&
              !inRaw) {
            continue;
          }
          final dst = inRaw ? f.path : '$rawImagesDir/wa_${baseName(f.path)}';
          final noExt = dst.contains('.')
              ? dst.substring(0, dst.lastIndexOf('.'))
              : dst;
          final jd = '$noExt.jpg';
          if (!usedDst.add(jd))
            continue; // نفس الاسم من مصدرين: يتعمل بالترتيب زي الأول
          final rot = c['rot'] as int;
          final src = f.path;
          preFix[src] = limited(() => fixImageAsync(src, jd, rot));
        } catch (_) {}
      }
    }

    // ═════════ المرحلة 1: قراءة الصور (متوازي: صورتين مع بعض) ═════════
    Directory(tmpDir).createSync(recursive: true);
    final receiptAt = List<ReceiptItem?>.filled(todo.length, null);
    final ignoredAt = List<ReceiptItem?>.filled(todo.length, null);
    var nextIdx = 0;
    var doneCount = 0;

    final cropStore = _loadCrops(); // v106: مرة واحدة للفحص كله (السكنر اليدوي المحفوظ)
    Future<void> runWorker(int wid) async {
      final recognizer = recognizers[wid];
      while (true) {
        if (stopReq || !mounted) break;
        final i = nextIdx++;
        if (i >= todo.length) break;
        final f = todo[i];
        var tag = '';
        try {
          var workPath = f.path;
          int? rotDeg;
          final ckey = '${baseName(f.path)}:${f.lengthSync()}';
          final fxPre = fixes[ckey];
          final kindPre = kindOverrideOf(fixes, ckey);
          final ignPre = kindPre == 'batch'
              ? 'keep'
              : ((fxPre is Map && fxPre['ign'] is String)
                    ? fxPre['ign'] as String
                    : null);
          final ce = _scanCache[ckey];
          if (ce is Map && ce['v'] == _kScanVer) {
            final kind = ce['k'];
            var hit = true;
            if (ignPre == 'keep' && kind != 'receipt') hit = false;
            if (kindPre == 'sys' && kind != 'console') hit = false;
            // v106: باتش محفوظ من غير BATCH CLOSED قبل كشف ملخص A2R SYSTEM: يتقرا تاني مرة واحدة
            // v107: «غلط» يدوي على باتش = يفضل باتش مستبعد (الكشف التلقائي ما يغيرهوش)
            final uxPre = kindPre == null && fxPre is Map && fxPre['ux'] == true;
            if (uxPre && kind == 'console') hit = false;
            if (kind == 'receipt' &&
                kindPre == null &&
                !uxPre &&
                ce['nobc'] == true &&
                ce['v106'] != true)
              hit = false;
            if (kind == 'none' && autoRotate && ce['ar'] != true) hit = false;
            // v109: صورة سيستم اتسجلت ومبلغها مش مقروء: تتقرا تاني مرة واحدة (قراءة SYSTEM TOTAL + إزالة التموجات)
            if (kind == 'console' && ce['amt'] == null && ce['v109'] != true) hit = false;
            // v112: صورة سيستم اتسجلت وأعدادها «متناقضة» (الإجمالي مقروء والإلكترونية لأ): تتقرا تاني مرة واحدة
            // بقراءة العناوين الجديدة (العربي المتلخبط جنب CARD كان بيدّي رقم غلط)
            if (kind == 'console' &&
                ce['ta'] != null &&
                ce['tx'] == null &&
                ce['man'] != true &&
                ce['v112'] != true) {
              hit = false;
            }
            // v113: صورة سيستم من غير عدد إلكتروني (إيصال A2R SYSTEM متصور من الشاشة): تتقرا تاني مرة واحدة.
            // التعديل اليدوي محفوظ في التصحيحات وبيترجع فوق القراءة الجديدة (مش بيضيع)
            if (kind == 'console' && ce['tx'] == null && ce['v113'] != true) {
              hit = false;
            }
            if (kind == 'pay' && ce['auto'] == null) hit = false;
            if (hit && kind == 'receipt') {
              final ct = ce['tid'];
              if (ct is String && !terminals.containsKey(ct)) hit = false;
              if (_cacheNeedsV101(ce)) hit = false;
              // v96: صورة واتساب اتسجلت قبل كده كإيصال ومفيهاش ترمنل ولا مبلغ: تتقرا تاني علشان تتشال لو مش مستند
              if (ct == null &&
                  ((ce['amt'] as num?) ?? 0) <= 0 &&
                  ignPre != 'keep' &&
                  manualPaths == null &&
                  ce['g96'] != true &&
                  !f.path.startsWith('$rawImagesDir/')) {
                hit = false;
              }
            }
            if (hit && kind == 'console') {
              final ca = (ce['amt'] as num?)?.toDouble();
              final cd = ce['date'] as String?;
              final amtLooksDate =
                  ca != null &&
                  cd != null &&
                  (ca.toStringAsFixed(2) == cd ||
                      (ca < 32 && ce['man'] != true));
              if (consoleCacheRetry(ce, amtLooksDate)) hit = false;
            }
            if (hit) {
              try {
                File('$outputDir/ocr_debug.txt').writeAsStringSync(
                  kind == 'none'
                      ? 'SKIP(مش مستند) ${baseName(f.path)} (من الكاش)\n'
                      : '##### ${baseName(f.path)} (من الكاش: $kind${kind == 'receipt' ? ' tid=${ce['tid']}' : ''})\n',
                  mode: FileMode.append,
                );
              } catch (_) {}
              if (kind == 'console') {
                final cs0 = SysTotal.fromJson({
                  ...ce,
                  if (((ce['p'] as String?) ?? '').isEmpty) 'p': f.path,
                });
                cs0.srcKey ??= ckey;
                applySysFix(cs0);
                sysReads.add(cs0);
              } else if (kind == 'pay') {
                excludedPay.add(baseName(f.path));
                if (ignPre != 'drop' && ce['auto'] != true) {
                  final igItem = ReceiptItem(
                    path: f.path,
                    key: ckey,
                    how: 'none',
                    ignoredDoc: true,
                  );
                  ignoredAt[i] = igItem;
                  processedItems.add(igItem);
                }
              } else if (kind == 'receipt') {
                final rot = ce['rot'];
                final inRawC = f.path.startsWith('$rawImagesDir/');
                final dstC = inRawC
                    ? f.path
                    : '$rawImagesDir/wa_${baseName(f.path)}';
                File lf;
                if (rot is int) {
                  final noExtC = dstC.contains('.')
                      ? dstC.substring(0, dstC.lastIndexOf('.'))
                      : dstC;
                  final jdC = '$noExtC.jpg';
                  await (preFix[f.path] ?? fixImageAsync(f.path, jdC, rot));
                  if (jdC != dstC && inRawC) {
                    try {
                      File(dstC).deleteSync();
                    } catch (_) {}
                  }
                  lf = File(jdC);
                } else if (inRawC || File(dstC).existsSync()) {
                  lf = File(dstC);
                } else {
                  await fixImageAsync(f.path, dstC, 0);
                  lf = File(dstC);
                }
                final cItem = _receiptFromCache(
                  Map<String, dynamic>.from(ce),
                  ckey,
                  lf.path,
                );
                // v106: سكنر يدوي محفوظ بعد آخر قراءة: المبلغ يتقرا تاني من نتيجة السكنر (مرة واحدة)
                final edC = ocrImageOf(lf.path, store: cropStore);
                if (edC != lf.path && !stopReq) {
                  final edId = sourceIdentity(edC);
                  if (ce['ed'] != edId) {
                    try {
                      final er = await readBatchImage(
                        edC,
                        recognizer,
                        '$tmpDir/w${wid}_ed_enh.jpg',
                      );
                      applyEditedRead(cItem, er);
                      _cachePut(ckey, {
                        ..._receiptToCache(cItem, ce['rot'] as int?),
                        'g96': true,
                        'ed': edId,
                      });
                      _dbg('EDITED_READ ${baseName(f.path)} amt=${cItem.amount}');
                    } catch (_) {}
                  }
                }
                applyReceiptFix(cItem, fixes, ckey);
                receiptAt[i] = cItem;
                processedItems.add(cItem);
              }
              doneCount++;
              if (mounted &&
                  (doneCount % 10 == 0 || doneCount == todo.length)) {
                setState(() {
                  progress = (doneCount / todo.length) * 0.5;
                  status = 'فحص OCR: $doneCount من ${todo.length} (محفوظ)';
                });
              }
              continue;
            }
          }
          final swF = Stopwatch()..start(); // v101: وقت كل صورة في ocr_debug.txt (للتشخيص بس)
          var res = await recognizer.processImage(
            InputImage.fromFilePath(workPath),
          );
          final msOcr1 = swF.elapsedMilliseconds;
          if (stopReq) break;
          final fkey = '${baseName(f.path)}:${f.lengthSync()}';
          final fxm = fixes[fkey];
          final kindOv = kindOverrideOf(fixes, fkey);
          final ign = kindOv == 'batch'
              ? 'keep'
              : ((fxm is Map && fxm['ign'] is String)
                    ? fxm['ign'] as String
                    : null);
          final uxPin = kindOv == null && fxm is Map && fxm['ux'] == true; // v107
          if ((ign != 'keep' && !uxPin) || kindOv == 'sys') {
            final sp = parseSysConsole(
              res.text,
              baseName(f.path),
              rt: res,
              path: f.path,
              force: kindOv == 'sys',
            );
            if (sp != null) {
              final spFull = stopReq
                  ? sp
                  : await _sysSecondRead(
                      sp,
                      f.path,
                      '$tmpDir/w${wid}_sys_enh.jpg',
                      recognizer,
                    );
              spFull.srcKey ??= fkey;
              applySysFix(spFull);
              sysReads.add(spFull);
              _cachePut(fkey, {'k': 'console', 'v109': true, 'v112': true, 'v113': true, 'v114r': true, ...spFull.toJson()});
              try {
                File('$outputDir/ocr_debug.txt').writeAsStringSync(
                  '##### ${baseName(f.path)} (سيستم) tid=${spFull.tid} amt=${spFull.amount} ⏱ ${swF.elapsedMilliseconds}ms (OCR1 ${msOcr1}ms)\n'
                  // v109: لو المبلغ مش مقروء: النص المقروء نفسه (للتشخيص بس)
                  '${spFull.amount == null ? '${res.text.length > 3000 ? res.text.substring(0, 3000) : res.text}\n\n' : ''}',
                  mode: FileMode.append,
                );
              } catch (_) {}
              tag = ' (صورة سيستم)';
              doneCount++;
              if (mounted) {
                setState(() {
                  progress = (doneCount / todo.length) * 0.5;
                  status = 'فحص OCR: $doneCount من ${todo.length}$tag';
                });
              }
              continue;
            }
          }
          if (ign != 'keep' && !uxPin && _isIdSlip(res)) {
            _cachePut(fkey, {'k': 'slip'});
            doneCount++;
            if (mounted) {
              setState(() {
                progress = (doneCount / todo.length) * 0.5;
                status = 'فحص OCR: $doneCount من ${todo.length}';
              });
            }
            continue;
          }
          var isReceipt =
              receiptScore(res.text) >= 2 || findTerminalIn([res.text]) != null;
          if (ign == 'keep' || uxPin) isReceipt = true;
          var skipPay = false;
          var autoPay = false;
          if (isReceipt &&
              ign != 'keep' &&
              !uxPin &&
              classifyReceipt(res.text) == 'payment') {
            isReceipt = false;
            skipPay = true;
            autoPay = isPaymentPhoto(res.text);
          }

          SysTotal? sysRot;
          var sysRotSrc = f.path;
          if (!isReceipt && !skipPay && autoRotate) {
            for (final deg in const [0, 90, 270, 180]) {
              if (stopReq) break;
              final tp = '$tmpDir/w${wid}_rot_$deg.jpg';
              try {
                final wrote = await fixImageAsync(f.path, tp, deg);
                if (!wrote) continue;
                final r2 = await recognizer.processImage(
                  InputImage.fromFilePath(tp),
                );
                if (ign != 'keep') {
                  final sp2 = parseSysConsole(
                    r2.text,
                    baseName(f.path),
                    rt: r2,
                    path: f.path,
                  );
                  if (sp2 != null) {
                    sysRot = sp2;
                    sysRotSrc = tp;
                    break;
                  }
                }
                if ((receiptScore(r2.text) >= 2 ||
                        findTerminalIn([r2.text]) != null) &&
                    classifyReceipt(r2.text) != 'payment') {
                  res = r2;
                  workPath = tp;
                  rotDeg = deg;
                  isReceipt = true;
                  break;
                }
              } catch (_) {}
            }
          }

          if (stopReq) break;
          // v96: صورة واتساب مش مستند (مفيهاش علامة بنك أكيدة) → بتتشال خالص
          var notDoc = false;
          if (isReceipt &&
              sysRot == null &&
              manualPaths == null &&
              ign != 'keep' &&
              !f.path.startsWith('$rawImagesDir/') &&
              !looksLikeBankDoc(res.text)) {
            isReceipt = false;
            notDoc = true;
          }
          if (sysRot != null) {
            final spFull = stopReq
                ? sysRot
                : await _sysSecondRead(
                    sysRot,
                    sysRotSrc,
                    '$tmpDir/w${wid}_sys_enh.jpg',
                    recognizer,
                  );
            spFull.srcKey ??= fkey;
            applySysFix(spFull);
            sysReads.add(spFull);
            _cachePut(fkey, {'k': 'console', 'v109': true, 'v112': true, 'v113': true, 'v114r': true, ...spFull.toJson()});
            try {
              File('$outputDir/ocr_debug.txt').writeAsStringSync(
                '##### ${baseName(f.path)} (سيستم متلفّة) tid=${spFull.tid} amt=${spFull.amount} ⏱ ${swF.elapsedMilliseconds}ms (OCR1 ${msOcr1}ms)\n',
                mode: FileMode.append,
              );
            } catch (_) {}
            doneCount++;
            if (mounted) {
              setState(() {
                progress = (doneCount / todo.length) * 0.5;
                status = 'فحص OCR: $doneCount من ${todo.length} (صورة سيستم)';
              });
            }
            continue;
          }
          if (isReceipt) {
            final key = '${baseName(f.path)}:${f.lengthSync()}';
            var a = analyzeLines(toLines(res));
            double? alt;
            bool hasBatchClosed = _hasBatchClosedText(res.text);
            bool hasReprint = RegExp(
              r'REPRINT|SUMMARY|DUPLICATE',
              caseSensitive: false,
            ).hasMatch(res.text.toUpperCase());

            final needSecond = _needSecondRead(a, res.text, hasReprint);
            if (needSecond && !stopReq) {
              try {
                final ep = '$tmpDir/w${wid}_enh.jpg';
                await enhanceImageAsync(workPath, ep);
                final res2 = await recognizer.processImage(
                  InputImage.fromFilePath(ep),
                );
                final a2 = analyzeLines(toLines(res2));
                if (_hasBatchClosedText(res2.text)) hasBatchClosed = true;
                if (RegExp(
                  r'REPRINT|SUMMARY|DUPLICATE',
                  caseSensitive: false,
                ).hasMatch(res2.text.toUpperCase()))
                  hasReprint = true;
                try {
                  File('$outputDir/ocr_debug.txt').writeAsStringSync(
                    '##### ${baseName(f.path)} (2nd read) total=${a2.val} ok=${a2.ok}\n',
                    mode: FileMode.append,
                  );
                } catch (_) {}
                alt = mergeSecondRead(a, a2);
              } catch (_) {}
            }

            if (a.tid == null) {
              final fnNum = int.tryParse(baseName(f.path).split('.').first);
              final ft = fnNum != null ? numToTid[fnNum] : null;
              if (ft != null &&
                  (a.row == null || terminals[ft]!.excelRow == a.row)) {
                a.tid = ft;
                a.row = terminals[ft]!.excelRow;
                a.unitName = terminals[ft]!.unitName;
                a.how = 'file-number';
              }
            }
            try {
              File('$outputDir/ocr_debug.txt').writeAsStringSync(
                '##### ${baseName(f.path)} => tid=${a.tid} how=${a.how} total=${a.val} ok=${a.ok} alt=$alt rotated=${workPath != f.path} ⏱ ${swF.elapsedMilliseconds}ms (OCR1 ${msOcr1}ms)\n'
                '${a.debug}\n--- raw ML Kit ---\n${res.text}\n\n',
                mode: FileMode.append,
              );
            } catch (_) {}

            final inRaw = f.path.startsWith('$rawImagesDir/');
            final dst = inRaw ? f.path : '$rawImagesDir/wa_${baseName(f.path)}';
            File localFile;
            if (workPath != f.path) {
              final noExt = dst.contains('.')
                  ? dst.substring(0, dst.lastIndexOf('.'))
                  : dst;
              final jd = '$noExt.jpg';
              File(workPath).copySync(jd);
              if (jd != dst && inRaw) {
                try {
                  File(dst).deleteSync();
                } catch (_) {}
              }
              localFile = File(jd);
            } else if (inRaw || File(dst).existsSync()) {
              localFile = File(dst);
            } else {
              await fixImageAsync(f.path, dst, 0);
              localFile = File(dst);
            }
            // v106: الصورة دي عليها سكنر يدوي محفوظ: المبلغ يتقرا من نتيجة السكنر (مش الصورة المستلمة)
            final edited = ocrImageOf(localFile.path, store: cropStore);
            if (edited != localFile.path && !stopReq) {
              try {
                final er = await readBatchImage(
                  edited,
                  recognizer,
                  '$tmpDir/w${wid}_ed_enh.jpg',
                );
                final tid0 = a.tid, row0 = a.row, unit0 = a.unitName, how0 = a.how;
                a = er.a;
                if (a.tid == null && tid0 != null) {
                  a.tid = tid0;
                  a.row = row0;
                  a.unitName = unit0;
                  a.how = how0;
                }
                alt = er.alt;
                hasBatchClosed = er.batchClosed;
                hasReprint = er.reprint;
                _dbg('EDITED_READ ${baseName(f.path)} amt=${a.val}');
              } catch (_) {}
            }

            final item = ReceiptItem(
              path: localFile.path,
              tid: a.tid,
              orderNum: a.tid != null ? terminals[a.tid]!.orderNum : null,
              row: a.row,
              unitName: a.unitName,
              amount: a.val,
              date: a.date,
              key: key,
              ok: a.ok,
              how: a.how,
              batches: a.batches,
              alt: alt,
              reprintSummary: hasReprint,
              missingBatchClosed: !hasBatchClosed,
            );
            item.txn = a.txn;
            item.cands = a.cands;
            item.multiNote = a.multiNote;
            item.nearNote = a.nearNote;

            _cachePut(key, {
              ..._receiptToCache(item, workPath != f.path ? rotDeg : null),
              'g96': true, // اتعدّى فحص "مستند ولا لأ" بتاع v96
              if (edited != localFile.path) 'ed': sourceIdentity(edited),
            });
            applyReceiptFix(item, fixes, key);
            receiptAt[i] = item;
            processedItems.add(item);
          } else if (skipPay) {
            excludedPay.add(baseName(f.path));
            _cachePut(fkey, {'k': 'pay', 'auto': autoPay});
            if (autoPay) _dbg('AUTO_DROP_PAY ${baseName(f.path)}');
            if (ign != 'drop' && !autoPay) {
              final igItem = ReceiptItem(
                path: f.path,
                key: fkey,
                how: 'none',
                ignoredDoc: true,
              );
              ignoredAt[i] = igItem;
              processedItems.add(igItem);
            }
          } else {
            _cachePut(fkey, {'k': 'none', 'ar': autoRotate});
            try {
              File('$outputDir/ocr_debug.txt').writeAsStringSync(
                'SKIP(مش مستند) ${baseName(f.path)}${notDoc ? ' (كلمات قليلة من غير علامة بنك)' : ''} ⏱ ${swF.elapsedMilliseconds}ms (OCR1 ${msOcr1}ms)\n',
                mode: FileMode.append,
              );
            } catch (_) {}
          }
        } catch (e) {
          warnings.add(
            '${baseName(f.path)}: فشلت القراءة (${e.toString().split('\n').first})',
          );
        }

        doneCount++;
        if (_scanCacheDirty >= 25) await saveScanCache();
        if (mounted) {
          setState(() {
            progress = (doneCount / todo.length) * 0.5;
            status = 'فحص OCR: $doneCount من ${todo.length}$tag';
          });
        }
      }
    }

    try {
      await Future.wait([
        for (var w = 0; w < recognizers.length; w++) runWorker(w),
      ]);
    } finally {
      for (final r in recognizers) {
        await r.close();
      }
    }
    for (final it in receiptAt) {
      if (it != null) rawReceipts.add(it);
    }
    for (final ig in ignoredAt) {
      if (ig != null) ignoredItems.add(ig);
    }

    final combined = mergeReviewedReceipts(rawReceipts, previousReceipts);
    rawReceipts
      ..clear()
      ..addAll(combined);
    for (final old in previousSystems) {
      if (!sysReads.any((x) => x.file == old.file)) sysReads.add(old);
    }
    await saveScanCache();
    for (final s in sysReads) {
      if (s.tid == null) {
        warnings.add(
          '${s.file}: صورة سيستم (A2R Operations Console) بس مش قادر أقرا رقم الترمنل - هتتربط بالمبلغ لو مطابق لباتش ماكينة واحدة بس، وإلا "راجع الماكينة"',
        );
      }
      if (s.amount == null) {
        warnings.add(
          '${s.file}: صورة سيستم (A2R Operations Console) بس مش قادر أقرا المبلغ - مش محسوبة كباتش',
        );
      }
    }

    // العناصر المؤقتة اللي ظهرت أثناء القراءة: بتتشال هنا وبتتضاف تاني مرتبة في آخر المعالجة
    void dropProvisional() => processedItems.removeWhere(
      (e) => rawReceipts.contains(e) || ignoredItems.contains(e),
    );

    if (stopReq) {
      dropProvisional();
      if (mounted) {
        setState(() {
          busy = false;
          status = 'اتوقف الفحص. اضغط "فحص التقفيل" لو عايز تبدأ من جديد.';
        });
      }
      return;
    }

    if (rawReceipts.isEmpty) {
      dropProvisional();
      processedItems.addAll(ignoredItems);
      setState(() {
        busy = false;
        status =
            'تم فحص ${todo.length} صورة، ولم يتم العثور على إيصالات مطابقة.';
      });
      return;
    }

    // ═════════ المرحلة 2: التكرار وترقيم الماكينات ═════════
    setState(() => status = 'مراجعة التكرار وترقيم الماكينات...');
    final prio = <String, int>{
      'manual': 0,
      'terminal': 0,
      'new-terminal': 0,
      'fuzzy': 1,
      'file-number': 2,
    };
    final withTid = rawReceipts
        .where((r) => r.tid != null && !r.userExcluded)
        .toList();
    withTid.sort((a, b) {
      final c = (prio[a.how] ?? 3).compareTo(prio[b.how] ?? 3);
      return c != 0
          ? c
          : rawReceipts.indexOf(a).compareTo(rawReceipts.indexOf(b));
    });

    final taken = <int, ReceiptItem>{};
    for (final r in withTid) {
      final n = r.orderNum!;
      final prev = taken[n];
      if (prev == null) {
        taken[n] = r;
      } else if (r.amount > 0 &&
          (prev.amount - r.amount).abs() < 0.005 &&
          sameDay(prev, r)) {
        if (r.dupDecision == 'drop') {
          r.userExcluded =
              true; // انت قررت قبل كده إنه مكرر (بيفضل ظاهر وتقدر ترجّعه)
          r.dupOf = n;
          warnings.add(
            '${baseName(r.path)}: إيصال مكرر للماكينة $n (استبعدته قبل كده - تقدر ترجّعه)',
          );
        } else if (r.dupDecision == 'keep') {
          r.origTid = r.tid; // انت قررت قبل كده إنه باتش تاني حقيقي
          r.tid = null;
          r.conflict = true;
        } else {
          // نفس الماكينة ونفس المبلغ = مشكوك إنه مكرر: بيدخل المراجعة (مش بيتستبعد)
          r.dupSuspect = true;
          r.dupOf = n;
          warnings.add(
            '${baseName(r.path)}: نفس الماكينة $n ونفس المبلغ '
            '${r.amount.toStringAsFixed(2)} (مشكوك إنه مكرر) - راجعه من زر المراجعة',
          );
        }
      } else {
        r.origTid = r.tid;
        r.tid = null;
        r.conflict = true;
      }
    }

    final usedSuffix = <String>{};
    void giveSuffix(ReceiptItem r) {
      var k = 2;
      while (usedSuffix.contains('${r.origTid}:$k')) {
        k++;
      }
      usedSuffix.add('${r.origTid}:$k');
      r.tid = r.origTid;
      r.suffix = k;
      r.how = 'extra-batch';
    }

    for (final r in rawReceipts) {
      if (r.skip || r.userExcluded || r.tid != null || r.row == null) continue;
      if (r.conflict &&
          (r.how == 'manual' ||
              r.how == 'terminal' ||
              r.how == 'new-terminal' ||
              r.how == 'fuzzy' ||
              r.dupDecision == 'keep')) {
        giveSuffix(r); // نفس الماكينة بمبلغ مختلف = باتش إضافي
        continue;
      }
      final free = <int>[];
      for (var n = 1; n <= machineCount; n++) {
        if (numToTid[n] != null &&
            terminals[numToTid[n]!]?.excelRow == r.row &&
            !taken.containsKey(n)) {
          free.add(n);
        }
      }
      if (free.isNotEmpty) {
        final n = free.first;
        final t = numToTid[n]!;
        r.tid = t;
        r.orderNum = n;
        r.unitName = terminals[t]!.unitName;
        taken[n] = r;
        r.how = r.conflict ? 'conflict' : 'auto-number';
      } else if (r.origTid != null) {
        giveSuffix(r);
      }
    }

    final kept = rawReceipts.where((r) => !r.skip).toList();

    // التاريخ الأكثر تكراراً + تحذيرات
    final dateVotes = <String, int>{};
    for (final r in kept) {
      if (r.date != null) dateVotes[r.date!] = (dateVotes[r.date!] ?? 0) + 1;
    }
    final mainDate = mostCommon(
      dateVotes.keys.expand((k) => List.filled(dateVotes[k]!, k)).toList(),
    )?.key;

    final nowD = DateTime.now();
    final todayStr = '${nowD.day}.${nowD.month}';
    for (final r in kept) {
      final nm = baseName(r.path);
      if (mainDate != null &&
          r.date != null &&
          r.date != mainDate &&
          r.dateFix == null) {
        if (mainDate == todayStr && _truncatedDay(r.date!, mainDate)) {
          r.date = mainDate; // قراءة مقطوعة (1 بدل 18) مش تاريخ مختلف
        } else {
          r.dateOdd = true; // بيدخل المراجعة
          r.dateMain = mainDate;
        }
      }
      if (r.nearNote != null) warnings.add('$nm: ${r.nearNote}');
      if (r.row != null && r.amount > 0) {
        if (!r.ok)
          warnings.add(
            '$nm: ${r.unitName} = ${r.amount.toStringAsFixed(2)} (راجع المبلغ يدوياً)',
          );
        if (r.alt != null) {
          warnings.add(
            '$nm: القراءة التانية للمبلغ ${r.alt!.toStringAsFixed(2)} مختلفة عن ${r.amount.toStringAsFixed(2)} - راجع الصورة',
          );
        }
        if (autoLearnMachines &&
            r.tid != null &&
            isLearnedTerminal(r.tid!)) {
          warnings.add(
            '$nm: 🆕 ماكينة جديدة اتسجلت لوحدها: ${r.tid} → ${r.unitName} (ماكينة ${r.orderNum}) - راجعها في إدارة الماكينات',
          );
        }
        if (r.how == 'extra-batch') {
          warnings.add(
            '$nm: الماكينة ${r.orderNum} ظهرت في صورة تانية بمبلغ مختلف - اتحسبت كباتش إضافي ${r.suffix}',
          );
        } else if (r.how == 'auto-number' || r.how == 'conflict') {
          warnings.add(
            '$nm: رقم الماكينة اتحدد تلقائياً (${r.orderNum}) - اتأكد منه',
          );
        } else if (!(r.how == 'terminal' ||
            r.how == 'new-terminal' ||
            r.how == 'fuzzy' ||
            r.how == 'manual')) {
          warnings.add('$nm: الوحدة اتحددت بالاسم/الميرشانت فقط');
        }
      } else {
        warnings.add('$nm: مش قادر أقرا المبلغ أو الوحدة - اضغط تعديل');
      }
    }

    if (stopReq) {
      dropProvisional();
      if (mounted) {
        setState(() {
          busy = false;
          status = 'اتوقف الفحص. اضغط "فحص التقفيل" لو عايز تبدأ من جديد.';
        });
      }
      return;
    }

    // ═════════ المرحلة 3: إعادة التسمية (على مرحلتين عشان التعارض) ═════════
    setState(() => status = 'إعادة تسمية الصور وترتيبها...');
    final cropBindings = <ReceiptItem, Map>{
      for (final r in kept)
        if (cropRecord(r.path) != null)
          r: Map<String, dynamic>.from(cropRecord(r.path)!),
    };
    final cropOldNames = {for (final r in kept) r: baseName(r.path)};
    final moves = <ReceiptItem>[];
    final newNames = <ReceiptItem, String>{};
    var dupN = 0;
    for (final r in kept) {
      if (r.tid == null || r.orderNum == null) continue;
      final ext = r.path.split('.').last;
      final sfx = r.suffix != null
          ? '_${r.suffix}'
          : ((r.dupSuspect || r.userExcluded) ? '_dup${++dupN}' : '');
      final target = '$rawImagesDir/${r.orderNum}$sfx.$ext';
      if (r.path != target) {
        moves.add(r);
        newNames[r] = target;
      }
    }
    for (var k = 0; k < moves.length; k++) {
      final r = moves[k];
      final tmp = '$rawImagesDir/__tmp$k.${r.path.split('.').last}';
      try {
        r.path = File(r.path).renameSync(tmp).path;
      } catch (_) {}
    }
    for (final r in moves) {
      try {
        final dst = newNames[r]!;
        if (File(dst).existsSync() && sameReceiptFileBytes(r.path, dst)) {
          final redundant = r.path;
          r.path = dst;
          try {
            File(redundant).deleteSync();
          } catch (_) {}
        } else {
          if (File(dst).existsSync()) File(dst).deleteSync();
          r.path = File(r.path).renameSync(dst).path;
        }
      } catch (_) {}
    }

    final movedCropNames = {
      for (final r in kept) cropOldNames[r]!: baseName(r.path),
    };
    for (final e in cropBindings.entries)
      bindMovedCropRecord(e.value, e.key.path, names: movedCropNames);
    for (final r in kept) {
      if (fixes.containsKey(r.key) ||
          fixes.containsKey('image:${sourceIdentity(r.path)}'))
        saveFix(r);
    }
    dropProvisional();
    processedItems.addAll(kept);
    processedItems.addAll(ignoredItems);
    await rebuildFiles(lite: lite);
    try {
      Directory(tmpDir).deleteSync(recursive: true);
    } catch (_) {}

    if (!mounted) return;
    setState(() {
      busy = false;
      progress = 1.0;
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !busy,
      onPopInvokedWithResult: (didPop, _) async {
        if (!didPop && busy) {
          // الفحص شغال: نرجّع التطبيق للخلفية بس علشان الفحص يكمّل
          try {
            await _chan.invokeMethod('moveToBack');
          } catch (_) {}
        }
      },
      child: _buildScaffold(context),
    );
  }

  // v115: كارت الإيصال (اتنقل لدالة علشان التجميع بالوحدة)
  Widget _receiptCard(ReceiptItem item) {
    final Widget restoreBtn = TextButton.icon(
        style: TextButton.styleFrom(
          minimumSize: const Size(44, 44),
          padding: const EdgeInsets.symmetric(
            horizontal: 8,
          ),
          foregroundColor: _tone(context, kErr),
          textStyle: const TextStyle(
            fontSize: kFsSm,
            fontWeight: FontWeight.w700,
          ),
        ),
        icon: const Icon(Icons.undo, size: 18),
        label: const Text('رجّعه'),
        onPressed: busy
            ? null
            : () async {
                if (item.ign == 'drop') {
                  keepIgnored(item);
                  setState(() {});
                  _saveClosing(force: true);
                } else {
                  keepAsExtraBatch(item, processedItems);
                  await rebuildFiles();
                }
              },
      );
    final Widget menuBtn = PopupMenuButton<String>(
      tooltip: tr('المزيد'),
      padding: EdgeInsets.zero,
      onSelected: (v) {
        if (v == 'edit') {
          editReceipt(item);
        } else if (v == 'open') {
          openFile(item.path, 'image/*');
        } else if (v == 'share') {
          shareOneReceipt(item);
        } else if (v == 'retid') {
          reReadTerminal(item);
        } else if (v == 'rescan') {
          rescanSingleReceipt(item);
        } else if (v == 'asSys') {
          markReceiptAsSystem(item);
        }
      },
      itemBuilder: (_) => [
        PopupMenuItem(
          value: 'edit',
          child: w.Text(_l(context, 'تعديل', 'Edit')),
        ),
        PopupMenuItem(
          value: 'open',
          child: w.Text(
            _l(context, 'فتح الصورة', 'Open image'),
          ),
        ),
        PopupMenuItem(
          value: 'share',
          child: w.Text(
            _l(context, 'إرسال الصورة', 'Send image'),
          ),
        ),
        PopupMenuItem(
          value: 'retid',
          enabled: !busy,
          child: w.Text(
            _l(
              context,
              'إعادة قراءة الترمنل',
              'Re-read terminal',
            ),
          ),
        ),
        PopupMenuItem(
          value: 'rescan',
          enabled: !busy,
          child: w.Text(
            _l(
              context,
              'إعادة فحص الصورة دي فقط',
              'Rescan this image only',
            ),
          ),
        ),
        PopupMenuItem(
          value: 'asSys',
          enabled: !busy,
          child: w.Text(
            _l(
              context,
              'دي صورة سيستم',
              'This is a system photo',
            ),
          ),
        ),
      ],
    );
    // v115: الإيصال المستبعد بيصغر لكارت صغير زي المستبعد في «إيصالات الدفع»
    if (_isCompactExcluded(item)) {
      return _compactExcludedCard(item, restoreBtn, menuBtn);
    }
    return _swipeWrap(
      item,
      Card(
        margin: const EdgeInsets.symmetric(vertical: 2),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: item.reprintSummary
                ? _tone(context, kErr)
                : (item.missingBatchClosed
                      ? kReviewTone
                      : Theme.of(context).colorScheme.outlineVariant),
            width: item.reprintSummary
                ? 2.0
                : (item.missingBatchClosed ? 1.5 : 1.0),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        color: item.reprintSummary
            ? _tintBg(context, kErr, soft: true)
            : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 350),
          decoration: BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(
                color: _itemStatusColor(item),
                width: 4,
              ),
            ),
          ),
          child: ListTile(
            dense: true,
            visualDensity: VisualDensity.compact,
            contentPadding: const EdgeInsetsDirectional.fromSTEB(
              10,
              0,
              2,
              0,
            ),
            onTap: () => editReceipt(item),
            leading: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: _ReceiptThumb(
                key: ValueKey(item.path),
                path: item.path,
                load: !busy,
              ),
            ),
            title: Row(
              children: [
                Container(
                  width: 10,
                  height: 10,
                  margin: const EdgeInsetsDirectional.only(end: 8),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: _unitColor(item.row),
                  ),
                ),
                Flexible(
                  child: Text(
                    item.ignoredDoc || item.ign == 'drop'
                        ? 'مستند متجاهل - ${baseName(item.path)}'
                        : (item.orderNum != null
                              ? machineLabel(
                                  item.orderNum,
                                  item.unitName,
                                )
                              : (item.unitName ?? 'وحدة غير معروفة')),
                    style: const TextStyle(fontWeight: FontWeight.bold),
                  ),
                ),
                if (item.needsReview)
                  Padding(
                    padding: const EdgeInsetsDirectional.only(start: 6),
                    child: Icon(
                      Icons.swipe,
                      size: 14,
                      color: Theme.of(context)
                          .colorScheme
                          .onSurfaceVariant,
                    ),
                  ),
              ],
            ),
            subtitle: _receiptSubtitle(item),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (item.userExcluded) restoreBtn,
                // v115: الحالة chip واحدة فيها كلام بدل أيقونة بس
                if (item.needsReview)
                  _statusPill(context, 'مراجعة', kReviewTone)
                else if (item.ignoredDoc ||
                    item.ign == 'drop' ||
                    item.userExcluded)
                  _statusPill(context, 'مستبعد', Colors.blueGrey)
                else if (item.tid != null && item.amount > 0)
                  _statusPill(context, 'تمام', kOk)
                else
                  _statusPill(context, 'ناقص', kErr),
                menuBtn,
              ],
            ),
          ),
        ),
      ),
    );
  }

  static bool _isCompactExcluded(ReceiptItem i) =>
      !i.needsReview && (i.userExcluded || i.ignoredDoc || i.ign == 'drop');

  // كارت صغير للمستبعد: نفس شكل المستبعد في «إيصالات الدفع» (رمادي، الاسم متشطّب، سطر واحد)
  Widget _compactExcludedCard(
    ReceiptItem item,
    Widget restoreBtn,
    Widget menuBtn,
  ) {
    final cs = Theme.of(context).colorScheme;
    final doc = item.ignoredDoc || item.ign == 'drop';
    final name = doc
        ? 'مستند متجاهل - ${baseName(item.path)}'
        : (item.orderNum != null
              ? machineLabel(item.orderNum, item.unitName)
              : (item.unitName ?? 'وحدة غير معروفة'));
    final why = doc ? 'مستند متجاهل' : 'مستبعد (مكرر)';
    final line = item.amount > 0
        ? '$why • ${item.amount.toStringAsFixed(2)} ج.م'
        : why;
    return _swipeWrap(
      item,
      Card(
        key: ValueKey('cx_${item.path}'),
        margin: const EdgeInsets.symmetric(vertical: 2),
        clipBehavior: Clip.antiAlias,
        color: _tintBg(context, Colors.grey, strong: true),
        child: Container(
          decoration: const BoxDecoration(
            border: BorderDirectional(
              start: BorderSide(color: Colors.grey, width: 4),
            ),
          ),
          child: InkWell(
            onTap: () => editReceipt(item),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(12, 5, 4, 5),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: kFsMd,
                            decoration: TextDecoration.lineThrough,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          line,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: kFsSm,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (item.userExcluded) restoreBtn,
                  menuBtn,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  // v115: الإيصالات مجمّعة بالوحدة — عنوان بلون الوحدة فيه العدد والمجموع وعلامة ✓/⚠،
  // والمجموعة بتتقفل وتتفتح، والوحدة اللي فيها مراجعة بتفضل مفتوحة. الحسابات والترتيب جوه الوحدة زي ما هم.
  // بيتجمّع بس في «الترتيب الأصلي» و«رقم الماكينة» ومن غير بحث؛ باقي الترتيبات لستة واحدة زي الأول.
  final Set<String> _closedUnits = <String>{};

  String _unitKeyOf(ReceiptItem i) {
    if (i.ignoredDoc || i.ign == 'drop') return '~ign';
    return i.unitName ?? '~unk';
  }

  List<Widget> _receiptList(List<ReceiptItem> items) {
    if (_sort > 1 || _q.trim().isNotEmpty || items.length < 2) {
      return [for (final it in items) _receiptCard(it)];
    }
    final order = <String>[];
    final groups = <String, List<ReceiptItem>>{};
    for (final it in items) {
      final k = _unitKeyOf(it);
      if (!groups.containsKey(k)) {
        order.add(k);
        groups[k] = <ReceiptItem>[];
      }
      groups[k]!.add(it);
    }
    if (order.length < 2) return [for (final it in items) _receiptCard(it)];
    final out = <Widget>[];
    for (final k in order) {
      final g = groups[k]!;
      final review = g.any((e) => e.needsReview);
      final open = review || !_closedUnits.contains(k);
      out.add(_unitHeader(k, g, review, open));
      if (open) out.addAll([for (final it in g) _receiptCard(it)]);
    }
    return out;
  }

  Widget _unitHeader(String k, List<ReceiptItem> g, bool review, bool open) {
    final cs = Theme.of(context).colorScheme;
    final counted = g.where(
      (e) => !e.userExcluded && !e.ignoredDoc && e.ign != 'drop' && e.amount > 0,
    );
    final sum = counted.fold<double>(0, (a, e) => a + e.amount);
    final allOk = !review &&
        g.every(
          (e) =>
              e.userExcluded ||
              e.ignoredDoc ||
              e.ign == 'drop' ||
              (e.tid != null && e.amount > 0),
        );
    final name = k == '~ign'
        ? 'مستندات متجاهلة'
        : (k == '~unk' ? 'وحدة غير معروفة' : k);
    final col = k.startsWith('~') ? cs.outline : _unitColor(g.first.row);
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 2),
      child: Material(
        color: col.withAlpha(_isDark(context) ? 46 : 30),
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: review
              ? null
              : () => setState(() {
                  if (!_closedUnits.remove(k)) _closedUnits.add(k);
                }),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 46),
            child: Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(10, 6, 6, 6),
              child: Row(
                children: [
                  Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(color: col, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: w.Text(
                      '$name  •  ${g.length}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: kFsMd,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  w.Text(
                    _fmtMoney(sum),
                    textDirection: TextDirection.ltr,
                    style: const TextStyle(
                      fontSize: kFsMd,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Icon(
                    review
                        ? Icons.warning_amber_rounded
                        : (allOk ? Icons.check_circle : Icons.error_outline),
                    size: 20,
                    color: review
                        ? _tintBorder(context, kReviewTone)
                        : (allOk ? _tone(context, kOk) : _tone(context, kErr)),
                  ),
                  Icon(
                    open ? Icons.expand_less : Icons.expand_more,
                    size: 22,
                    color: review ? cs.outlineVariant : cs.onSurfaceVariant,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    AppSettings.of(context);
    final xlsx = latestOutput('.xlsx');
    final pdf = latestOutput('.pdf');
    final sysReviewCount = sysReads.where(_sysNeedsReview).length;
    final receiptReviewCount = processedItems
        .where((e) => e.needsReview)
        .length;
    final reviewCount = receiptReviewCount + sysReviewCount;
    final reviewOnlyEff = reviewOnly && reviewCount > 0;
    final sysOnlyEff = sysOnly && sysReads.isNotEmpty;
    final visItems = sysOnlyEff
        ? <ReceiptItem>[]
        : _visibleItems(reviewOnlyEff);
    _syncBadge(homeBadge, reviewCount);
    _bellReconcileHome();
    _publishClosing(processedItems, sysReads);
    homeBusyG = busy;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 54,
        titleSpacing: 12,
        title: const AppTitle(),
        actions: [
          const NotificationBellButton(),
          const HeaderButtons(),
          _moreMenu(context, busy: busy),
        ],
      ),
      // v115: الفحص من الشريط السفلي بس زي v114 (أحمد شال اللوحة اللي فوق)
      bottomNavigationBar: _scanBar(
        busy: busy,
        stopReq: stopReq,
        onStop: () => setState(() {
          chainAbort = true;
          stopReq = true;
        }),
        thisLabel: 'فحص التقفيل',
        onScanThis: () => runFullPipeline(),
        progress: progress,
      ),
      // v115: نفس الصفحة بتتقلب (قلب كارت) بين الباتشات وصور السيستم، وكل وش محتفظ بمكانه في السكرول
      body: CardFlip(
        flipped: sysFlip,
        back: _sysPageBody(),
        front: ListView(
        key: const PageStorageKey('pos2-closing-list'),
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
        children: [
          _statsRow(),
          const SizedBox(height: 8),
          _runAllCard(),
          _statusBox(status),
          const SizedBox(height: 6),
          _actionGrid([
            _quickBtnBig(
              Icons.add_photo_alternate_outlined,
              'يدوي',
              busy ? null : pickManualImages,
              primary: true,
            ),
            _quickBtnBig(
              Icons.drive_file_move_outlined,
              _l(context, 'نقل', 'Move'),
              busy ? null : transferOutputs,
              primary: true,
            ),
            _quickBtnBig(
              Icons.chat_outlined,
              'إرسال الكل',
              busy ? null : sendToWhatsApp,
              primary: true,
            ),
            _quickBtnBig(
              Icons.insights,
              _l(context, 'التقرير', 'Report'),
              processedItems.isEmpty && sysReads.isEmpty
                  ? null
                  : openClosingReport,
            ),
            _quickBtnBig(
              Icons.table_chart_outlined,
              'إكسيل',
              xlsx == null
                  ? null
                  : () => openFile(
                      xlsx,
                      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
                    ),
            ),
            _quickBtnBig(
              Icons.picture_as_pdf_outlined,
              'PDF',
              pdf == null ? null : () => openFile(pdf, 'application/pdf'),
            ),
          ]),
          const SizedBox(height: 6),
          _settingsCollapsed(
            context,
            '${customDir != null ? baseName(customDir!) : _l(context, 'واتساب', 'WhatsApp')} • ${_periodLabel()}'
            ' • ${_l(context, 'المخرجات', 'Output')}: ${customOut == null ? _l(context, 'الافتراضي', 'Default') : baseName(customOut!)}'
            '${autoScan ? ' • ${_l(context, 'فحص تلقائي ✓', 'Auto-scan ✓')}' : ''}',
            [
              _switchRow(
                'فحص تلقائي خفيف (يفحص الإيصال الجديد لوحده ويبعتلك إشعار بالنتيجة)',
                autoScan,
                (v) => _setAuto(v),
              ),
              const Divider(height: 4),
              _sourceChips(
                context,
                busy: busy,
                days: days,
                onDays: (d) {
                  setState(() => days = d);
                  sharedDays.value = d;
                },
                periodLabel: _periodLabel(),
                sourcePath: customDir,
                onPickSource: pickFolder,
                onUseWhatsApp: useWhatsApp,
              ),
              _outputCard(
                context,
                busy: busy,
                outPath: customOut ?? defaultOutputDir,
                outIsDefault: customOut == null,
                onPickOut: pickOutFolder,
                onUseDefaultOut: useDefaultOut,
                onOpenOut: () => openFolder(outputDir),
              ),
              _switchRow(
                'فحص الصور المقلوبة (أبطأ)',
                autoRotate,
                busy ? null : (v) => setState(() => autoRotate = v),
              ),
            ],
          ),
          if (processedItems.isNotEmpty || sysReads.isNotEmpty) ...[
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                _filterRowCompact(
                  reviewOnlyEff && !sysOnlyEff,
                  processedItems.length,
                  reviewCount,
                  (v) => setState(() {
                    reviewOnly = v;
                    sysOnly = false;
                  }),
                ),
                if (sysReads.isNotEmpty)
                  ChoiceChip(
                    label: Text(
                      'سيستم (${sysReads.length})',
                      style: const TextStyle(fontSize: kFsSm),
                    ),
                    visualDensity: const VisualDensity(
                      horizontal: -3,
                      vertical: -3,
                    ),
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    selected: sysOnlyEff,
                    onSelected: (v) => setState(() {
                      sysOnly = v;
                      if (v) reviewOnly = false;
                    }),
                  ),
              ],
            ),
            _reviewTools(
              context,
              hint: reviewCount > 0
                  ? _l(
                      context,
                      '💡 اسحب إيصال المراجعة: صح ✓ في ناحية وغلط ✗ في الناحية التانية',
                      '💡 Swipe a review receipt: OK ✓ one way, wrong ✗ the other',
                    )
                  : '',
              count: reviewCount,
              reviewOnly: reviewOnlyEff,
              busy: busy,
              onRestOk: _markRestOk,
            ),
            _listTools(
              context,
              remaining: reviewCount,
              total: processedItems.length,
              controller: _searchCtl,
              onQuery: (v) => setState(() => _q = v),
              sort: _sort,
              sortLabels: [
                _l(context, 'الترتيب الأصلي', 'Original order'),
                _l(context, 'رقم الماكينة', 'Machine number'),
                _l(context, 'المراجعة أولاً', 'Review first'),
                _l(context, 'المبلغ الأكبر', 'Largest amount'),
              ],
              onSort: (v) => setState(() => _sort = v),
            ),
          ],
          _sysStripRow(_alertStrip(), false),
          const SizedBox(height: 10),
          if (processedItems.isEmpty && busy) const _SkeletonList(),
          if (processedItems.isEmpty && !busy)
            _emptyState(
              context,
              Icons.receipt_long,
              _l(context, 'مفيش إيصالات لسه', 'No receipts yet'),
              _l(
                context,
                'اضغط "فحص التقفيل" علشان نقرا الباتشات وصور السيستم.',
                'Tap "Scan closing" to read the batches and system images.',
              ),
            ),
          if (sysOnlyEff)
            for (final s in sysReads) _sysCard(s)
          else if (sysReviewCount > 0)
            for (final s in sysReads.where(_sysNeedsReview)) _sysCard(s),
          if (!sysOnlyEff &&
              processedItems.isNotEmpty &&
              visItems.isEmpty &&
              sysReviewCount == 0)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Center(
                child: w.Text(_l(context, 'مفيش نتايج.', 'No results.')),
              ),
            ),
          ..._receiptList(visItems),
          const SizedBox(height: 64),
        ],
      ),
      ),
    );
  }
}

// ───────────────────── متصفح الفولدرات ─────────────────────
class FolderPicker extends StatefulWidget {
  final String start;
  const FolderPicker({super.key, required this.start});

  @override
  State<FolderPicker> createState() => _FolderPickerState();
}

String? _lastPickedFolder; // آخر فولدر اتختار (في الجلسة دي)

class _FolderPickerState extends State<FolderPicker> {
  late String path = widget.start;
  List<Directory> dirs = [];
  String? error;
  String q = '';
  final TextEditingController _search = TextEditingController();
  final ScrollController _crumbs = ScrollController();
  final List<List<Object>> shortcuts = []; // [أيقونة، اسم، مسار]

  @override
  void initState() {
    super.initState();
    load();
    _buildShortcuts();
  }

  @override
  void dispose() {
    _search.dispose();
    _crumbs.dispose();
    super.dispose();
  }

  void _buildShortcuts() {
    void add(IconData ic, String name, String p) {
      try {
        if (Directory(p).existsSync() && !shortcuts.any((e) => e[2] == p))
          shortcuts.add([ic, name, p]);
      } catch (_) {}
    }

    try {
      for (final d in findWhatsAppDocDirs()) {
        add(Icons.chat, 'واتساب - مستندات', d.path);
        break;
      }
      for (final d in findWhatsAppImageDirs()) {
        add(Icons.photo_library_outlined, 'واتساب - صور', d.path);
        break;
      }
    } catch (_) {}
    add(Icons.download, 'Download', '$root/Download');
    add(Icons.description_outlined, 'Documents', '$root/Documents');
    if (_lastPickedFolder != null)
      add(Icons.history, 'آخر اختيار', _lastPickedFolder!);
  }

  void load() {
    try {
      final l = Directory(path)
          .listSync()
          .whereType<Directory>()
          .where((d) => !baseName(d.path).startsWith('.'))
          .toList();
      l.sort(
        (a, b) =>
            baseName(a.path)
                .toLowerCase()
                .compareTo(baseName(b.path).toLowerCase()),
      );
      dirs = l;
      error = null;
    } catch (_) {
      dirs = [];
      error = 'مش قادر أفتح الفولدر ده.';
    }
  }

  void go(String p) {
    setState(() {
      path = p;
      q = '';
      _search.clear();
      load();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_crumbs.hasClients) _crumbs.jumpTo(_crumbs.position.maxScrollExtent);
    });
  }

  List<List<String>> _crumbList() {
    final out = <List<String>>[];
    var base = '';
    var rest = path;
    if (path == root || path.startsWith('$root/')) {
      out.add(['الذاكرة', root]);
      base = root;
      rest = path.substring(root.length);
    }
    var cur = base;
    for (final seg in rest.split('/').where((e) => e.isNotEmpty)) {
      cur = '$cur/$seg';
      out.add([seg, cur]);
    }
    if (out.isEmpty) out.add(['/', '/']);
    return out;
  }

  Future<void> _newFolder() async {
    final ctl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('فولدر جديد'),
        content: TextField(
          controller: ctl,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'اسم الفولدر'),
          onSubmitted: (v) => Navigator.pop(c, v),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, ctl.text),
            child: const Text('إنشاء'),
          ),
        ],
      ),
    );
    final n = name?.trim() ?? '';
    if (n.isEmpty || n.contains('/')) return;
    try {
      Directory('$path/$n').createSync();
      go('$path/$n');
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: w.Text('مش قادر أعمل الفولدر ده هنا.')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final canUp = path.length > root.length;
    final shown = q.trim().isEmpty
        ? dirs
        : dirs
              .where(
                (d) =>
                    baseName(d.path)
                        .toLowerCase()
                        .contains(q.trim().toLowerCase()),
              )
              .toList();
    final crumbs = _crumbList();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_crumbs.hasClients) _crumbs.jumpTo(_crumbs.position.maxScrollExtent);
    });
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 54,
        title: const Text('اختيار فولدر'),
        actions: [
          const HeaderButtons(),
          IconButton(
            tooltip: 'فولدر جديد',
            icon: const Icon(Icons.create_new_folder_outlined),
            onPressed: _newFolder,
          ),
        ],
      ),
      bottomNavigationBar: Material(
        elevation: 8,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: FilledButton.icon(
              onPressed: () {
                _lastPickedFolder = path;
                Navigator.pop(context, path);
              },
              icon: const Icon(Icons.check),
              label: w.Text(
                'اختيار "${baseName(path)}"',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              style: FilledButton.styleFrom(
                minimumSize: const Size(double.infinity, 50),
                textStyle: const TextStyle(fontSize: kFsLg),
              ),
            ),
          ),
        ),
      ),
      body: Column(
        children: [
          // مسار قابل للضغط (breadcrumb)
          Directionality(
            textDirection: TextDirection.ltr,
            child: SizedBox(
              height: 44,
              child: ListView(
                controller: _crumbs,
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                children: [
                  for (var i = 0; i < crumbs.length; i++) ...[
                    if (i > 0)
                      Icon(
                        Icons.chevron_right,
                        size: 18,
                        color: cs.onSurfaceVariant,
                      ),
                    Center(
                      child: ActionChip(
                        label: w.Text(
                          crumbs[i][0],
                          style: const TextStyle(fontSize: kFsMd),
                        ),
                        visualDensity: VisualDensity.compact,
                        backgroundColor: i == crumbs.length - 1
                            ? cs.primaryContainer
                            : null,
                        onPressed: i == crumbs.length - 1
                            ? null
                            : () => go(crumbs[i][1]),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (shortcuts.isNotEmpty)
            SizedBox(
              height: 42,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                children: [
                  for (final sc in shortcuts)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(end: 6),
                      child: ActionChip(
                        avatar: Icon(sc[0] as IconData, size: 18),
                        label: w.Text(
                          sc[1] as String,
                          style: const TextStyle(fontSize: kFsMd),
                        ),
                        visualDensity: VisualDensity.compact,
                        onPressed: () => go(sc[2] as String),
                      ),
                    ),
                ],
              ),
            ),
          if (dirs.length > 6 || q.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
              child: SizedBox(
                height: 40,
                child: TextField(
                  controller: _search,
                  onChanged: (v) => setState(() => q = v),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: 'بحث في الفولدرات',
                    prefixIcon: const Icon(Icons.search, size: 20),
                    contentPadding: const EdgeInsets.symmetric(vertical: 8),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(20),
                    ),
                  ),
                ),
              ),
            ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.all(12),
              child: w.Text(error!, style: TextStyle(color: cs.error)),
            ),
          Expanded(
            child: ListView(
              children: [
                if (canUp)
                  ListTile(
                    leading: const Icon(Icons.arrow_upward),
                    title: const Text('..'),
                    onTap: () => go(Directory(path).parent.path),
                  ),
                for (final d in shown)
                  ListTile(
                    leading: const Icon(Icons.folder),
                    title: Text(
                      baseName(d.path),
                      textDirection: TextDirection.ltr,
                    ),
                    onTap: () => go(d.path),
                  ),
                if (shown.isEmpty && error == null)
                  Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(
                      children: [
                        Icon(
                          Icons.folder_open,
                          size: 48,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(height: 8),
                        w.Text(
                          q.isEmpty
                              ? 'مفيش فولدرات جوه الفولدر ده'
                              : 'مفيش نتايج للبحث',
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ───────────────────── شاشة المراجعة ─────────────────────
// ───────── صورة بتتكبّر (قرصة بصباعين + دبل تاب) علشان تشوف تفاصيل الباتش ─────────
class ZoomableImage extends StatefulWidget {
  final String path;
  final ValueChanged<bool>?
  onZoom; // بيبلّغ لما الصورة تتكبّر/ترجع (علشان السحب بين الباتشات)
  final List<String>?
  paths; // لو موجودة: بتتعرض بدل الصورة الأصلية (الباتشات بعد القص، جنب بعض)
  final VoidCallback? onTap; // v116: ضغطة واحدة على الصورة (في مراجعة الباتش بتفتح التكبير)
  const ZoomableImage({
    super.key,
    required this.path,
    this.onZoom,
    this.paths,
    this.onTap,
  });

  @override
  State<ZoomableImage> createState() => _ZoomableImageState();
}

class _ZoomableImageState extends State<ZoomableImage> {
  final _tc = TransformationController();
  Offset _tap = Offset.zero;
  bool _zoomedNow = false;

  @override
  void initState() {
    super.initState();
    _tc.addListener(_onTc);
  }

  void _onTc() {
    final z = _tc.value.getMaxScaleOnAxis() > 1.05;
    if (z != _zoomedNow) {
      _zoomedNow = z;
      widget.onZoom?.call(z);
    }
  }

  @override
  void dispose() {
    _tc.removeListener(_onTc);
    _tc.dispose();
    super.dispose();
  }

  void _toggle() {
    if (_tc.value.getMaxScaleOnAxis() > 1.05) {
      _tc.value = Matrix4.identity();
    } else {
      const s = 3.0;
      final tx = -_tap.dx * (s - 1);
      final ty = -_tap.dy * (s - 1);
      _tc.value = Matrix4(s, 0, 0, 0, 0, s, 0, 0, 0, 0, 1, 0, tx, ty, 0, 1);
    }
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      onDoubleTapDown: (d) => _tap = d.localPosition,
      onDoubleTap: _toggle,
      child: InteractiveViewer(
        transformationController: _tc,
        minScale: 1,
        maxScale: 12,
        child: Center(
          child: (widget.paths != null && widget.paths!.isNotEmpty)
              ? Row(
                  children: [
                    for (final pp in widget.paths!)
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.all(2),
                          child: Image.file(
                            File(pp),
                            fit: BoxFit.contain,
                            filterQuality: FilterQuality.high,
                          ),
                        ),
                      ),
                  ],
                )
              : Image.file(
                  File(widget.path),
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.high,
                ),
        ),
      ),
    );
  }
}

class ReceiptZoomPage extends StatelessWidget {
  final String path;
  final String title;
  const ReceiptZoomPage({super.key, required this.path, required this.title});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        title: Text(title, style: const TextStyle(fontSize: kFsMd)),
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
      ),
      body: SafeArea(child: ZoomableImage(path: path)),
    );
  }
}

// v115: مراجعة صور السيستم بالسحب يمين/شمال للصورة اللي بعدها/قبلها (زي مراجعة الباتشات)
class SysReviewPager extends StatefulWidget {
  final List<SysTotal> items;
  final int initialIndex;
  final List<ReceiptItem> allItems;
  final ValueChanged<SysTotal>? onAsBatch;
  const SysReviewPager({
    super.key,
    required this.items,
    required this.allItems,
    this.initialIndex = 0,
    this.onAsBatch,
  });

  @override
  State<SysReviewPager> createState() => _SysReviewPagerState();
}

class _SysReviewPagerState extends State<SysReviewPager> {
  late final PageController _pc = PageController(
    initialPage: widget.initialIndex,
  );
  final ValueNotifier<bool> zoomed = ValueNotifier<bool>(false);
  final Set<_SysReviewPageState> pages = <_SysReviewPageState>{};
  late int idx = widget.initialIndex;

  @override
  void dispose() {
    _pc.dispose();
    zoomed.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
    valueListenable: zoomed,
    builder: (c, z, _) => PageView.builder(
      key: const ValueKey('pos2-sys-pager'),
      controller: _pc,
      // الصورة متكبّرة: السحب بيحرّك الصورة مش الصفحة
      physics: z
          ? const NeverScrollableScrollPhysics()
          : const PageScrollPhysics(),
      itemCount: widget.items.length,
      onPageChanged: (i) {
        zoomed.value = false;
        idx = i;
      },
      itemBuilder: (c, i) => SysReviewPage(
        key: ObjectKey(widget.items[i]),
        sys: widget.items[i],
        allItems: widget.allItems,
        pager: this,
        pos: i,
        onAsBatch: widget.onAsBatch == null
            ? null
            : () => widget.onAsBatch!(widget.items[i]),
      ),
    ),
  );
}

class SysReviewPage extends StatefulWidget {
  final SysTotal sys;
  final List<ReceiptItem> allItems;
  final VoidCallback? onAsBatch; // v109: «دي صورة باتش» من ⋮ الشاشة (التنفيذ بعد ما الشاشة تتقفل)
  final _SysReviewPagerState? pager; // v115: جوه السحب بين صور السيستم
  final int pos;
  const SysReviewPage({
    super.key,
    required this.sys,
    required this.allItems,
    this.onAsBatch,
    this.pager,
    this.pos = 0,
  });

  @override
  State<SysReviewPage> createState() => _SysReviewPageState();
}

class _SysReviewPageState extends State<SysReviewPage>
    with AutomaticKeepAliveClientMixin<SysReviewPage> {
  @override
  bool get wantKeepAlive => widget.pager != null; // التعديل اللي متحفظش بيفضل لما تسحب وترجع

  bool get _dirty {
    final amount = double.tryParse(amtCtl.text.replaceAll(',', '').trim());
    return tid != widget.sys.tid ||
        amount != widget.sys.amount ||
        cntCtl.text.trim() != cnt0;
  }

  // صورة تانية في السحب: اتعدلت فعلاً من ساعة ما اتفتحت
  bool get _touched =>
      tid != _tid0 || amtCtl.text != _amt0 || cntCtl.text.trim() != cnt0;
  late final String? _tid0;
  late final String _amt0;

  @override
  void initState() {
    super.initState();
    widget.pager?.pages.add(this);
    _tid0 = tid;
    _amt0 = amtCtl.text;
  }

  bool _valid() {
    final v = double.tryParse(amtCtl.text.replaceAll(',', '').trim());
    return v != null && v > 0;
  }

  late String? tid =
      widget.sys.tid != null && terminals.containsKey(widget.sys.tid)
      ? widget.sys.tid
      : null;
  late final TextEditingController amtCtl = TextEditingController(
    text: widget.sys.amount != null
        ? widget.sys.amount!.toStringAsFixed(2)
        : '',
  );
  late List<double> cands = List<double>.from(widget.sys.cands);
  late final String cnt0 = sysCountOf(widget.sys)?.toString() ?? ''; // متناقض = فاضي لحد ما تكتبه بنفسك
  late final TextEditingController cntCtl = TextEditingController(text: cnt0);
  bool reading = false;

  @override
  void dispose() {
    widget.pager?.pages.remove(this);
    amtCtl.dispose();
    cntCtl.dispose();
    super.dispose();
  }

  Future<void> _reRead() async {
    final imgPath = _sysImagePath(widget.sys);
    if (imgPath == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('الصورة مش موجودة.')));
      return;
    }
    setState(() => reading = true);
    final rec = TextRecognizer(script: TextRecognitionScript.latin);
    SysTotal? best;
    String bestText = '';
    String bestVar = '';
    List<int?>? cnt; // [إجمالي العمليات، الإلكترونية] من أول قراءة أعدادها راكبة على بعض
    String cntVar = '';
    var tries = 0;
    bool done() {
      final b = best;
      return b != null &&
          b.tid != null &&
          b.amount != null &&
          (cnt != null || tries >= 2);
    }
    try {
      Directory(tmpDir).createSync(recursive: true);
      for (final deg in const [0, 90, 270, 180]) {
        // v109: 2 = بعد إزالة التموجات (صورة شاشة) — بس لو المبلغ لسه مش مقروء
        for (final mode in const [1, 0, 2]) {
          final enh = mode == 1;
          if (mode == 2 && best?.amount != null) continue;
          final tp = '$tmpDir/resys_$deg.jpg';
          await fixImageAsync(imgPath, tp, deg);
          var rp = tp;
          if (enh) {
            rp = '$tmpDir/resys_${deg}_e.jpg';
            await enhanceImageAsync(tp, rp);
          } else if (mode == 2) {
            rp = '$tmpDir/resys_${deg}_dm.jpg';
            await demoireImageAsync(tp, rp);
          }
          final res = await rec.processImage(InputImage.fromFilePath(rp));
          tries++;
          final sp = parseSysConsole(
            res.text,
            widget.sys.file,
            rt: res,
            path: imgPath,
          );
          if (sp == null) continue;
          final vname = 'دوران $deg°${enh ? ' محسّنة' : (mode == 2 ? ' من غير تموجات' : ' أصلية')}';
          if (cnt == null && sp.txn != null) {
            cnt = [sp.txnAll, sp.txn];
            cntVar = vname;
          }
          final cur = best;
          if (cur == null ||
              (cur.tid == null && sp.tid != null) ||
              (cur.amount == null && sp.amount != null)) {
            best = sp;
            bestText = res.text;
            bestVar = vname;
          }
          for (final c in sp.cands) {
            if (!cands.any((x) => (x - c).abs() < 0.005)) cands.add(c);
          }
          if (done()) break;
        }
        if (done()) break;
      }
    } finally {
      await rec.close();
    }
    // تأكيد الترمنل بالمبلغ (رقم واحد غلط ممكن يطلع ماكينة تانية حقيقية)
    String? fixedFrom;
    String? reviewNote;
    final b0 = best;
    if (b0 != null) {
      final probe = SysTotal(
        b0.tid,
        b0.amount,
        b0.date,
        b0.printed,
        b0.file,
        unitCode: b0.unitCode,
        stripTid: b0.stripTid,
        paperTid: b0.paperTid,
      );
      _logSysFixes(
        reconcileSysTids([probe], batchAmtByTidOf(widget.allItems)),
      );
      if (probe.tid != b0.tid) {
        fixedFrom = b0.tid;
        b0.tid = probe.tid;
      }
      reviewNote = probe.review;
      // الأعداد: من القراءة الجديدة (ولو مش راكبة على بعض تبقى فاضية «—» بدل رقم غلط زي 19)
      widget.sys.txnAll = cnt?[0];
      widget.sys.txn = cnt?[1];
      try {
        await loadScanCache();
        final src =
            widget.sys.path.isNotEmpty && File(widget.sys.path).existsSync()
            ? widget.sys.path
            : imgPath;
        final key = '${baseName(src)}:${File(src).lengthSync()}';
        final prev = _scanCache[key];
        if (prev is Map && prev['k'] == 'console') {
          _cachePut(key, {
            ...Map<String, dynamic>.from(prev),
            'tx': widget.sys.txn,
            'ta': widget.sys.txnAll,
          });
          await saveScanCache();
        }
      } catch (_) {}
    }
    try {
      File('$outputDir/ocr_debug.txt')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          '##### ${widget.sys.file} (إعادة قراءة صورة السيستم: ${b0 == null ? 'مفيش قراءة نافعة' : bestVar}، $tries قراءة)\n'
          'tid=${b0?.tid}${fixedFrom != null ? ' (اتقرا $fixedFrom واتصحح بالمبلغ)' : ''}'
          '${reviewNote != null ? ' [$reviewNote]' : ''}'
          ' amt=${b0?.amount?.toStringAsFixed(2)}'
          ' عمليات=${cnt?[0] ?? '—'} إلكترونية=${cnt?[1] ?? '—'}${cnt != null ? ' ($cntVar)' : ' (الأعداد مش راكبة على بعض أو مش مقروءة)'}\n'
          '$bestText\n\n',
          mode: FileMode.append,
        );
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      reading = false;
      if (b0?.tid != null && terminals.containsKey(b0!.tid)) tid = b0.tid;
      if (b0?.amount != null) amtCtl.text = b0!.amount!.toStringAsFixed(2);
    });
    final cntTxt = b0 == null
        ? ''
        : ' • إلكترونية: ${cnt?[1] ?? '—'}';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: w.Text(
          b0?.tid != null
              ? '✅ اتقرا الترمنل ${b0!.tid}${b0.amount != null ? ' • المبلغ ${b0.amount!.toStringAsFixed(2)}' : ''}$cntTxt'
                    '${fixedFrom != null ? '\nالترمنل اتقرا $fixedFrom واتصحح بالمبلغ — اتأكد واضغط حفظ' : ''}'
                    '${reviewNote != null ? '\n⚠️ $reviewNote' : ''}'
              : 'مقدرتش أقرا الترمنل تلقائياً، اختار الماكينة من القايمة.',
        ),
      ),
    );
  }

  void _save({bool close = true}) {
    final v = double.tryParse(amtCtl.text.replaceAll(',', '').trim());
    if (v == null || v <= 0) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('اكتب مبلغ صحيح')));
      return;
    }
    widget.sys.tid = tid;
    widget.sys.amount = round2(v);
    widget.sys.cands = cands;
    widget.sys.manual = true;
    final ct = cntCtl.text.trim();
    if (ct != cnt0) {
      // إجمالي العمليات اتعدل يدوي (فاضي = يرجع للقراءة التلقائية)
      widget.sys.manualTotal = ct.isEmpty ? null : int.tryParse(ct);
    }
    saveSysFix(widget.sys);
    if (!close) return;
    if (widget.pager != null) {
      _leaveSystem(saved: true); // لو في صور تانية اتعدلت في السحب يسأل عليها
    } else {
      Navigator.pop(context, true);
    }
  }

  Future<void> _leaveSystem({bool saved = false}) async {
    // v115: في السحب: الصورة اللي قدامك + أي صورة تانية اتعدلت ومتحفظتش
    final dirty = <_SysReviewPageState>[
      if (!saved && _dirty) this,
      ...?widget.pager?.pages.where(
        (p) => p != this && p.mounted && p._touched,
      ),
    ];
    if (dirty.isNotEmpty) {
      final answer = await showDialog<int>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(
            dirty.length > 1
                ? 'تحفظ تعديل ${dirty.length} صور سيستم؟'
                : 'تحفظ تعديل السيستم؟',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, 0),
              child: const Text('كمّل تعديل'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(c, 1),
              child: const Text('تجاهل'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, 2),
              child: const Text('حفظ'),
            ),
          ],
        ),
      );
      if (!mounted || answer == null || answer == 0) return;
      if (answer == 2) {
        if (dirty.any((p) => !p._valid())) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('اكتب مبلغ صحيح')));
          return;
        }
        for (final p in dirty) {
          p._save(close: false);
        }
        if (mounted) Navigator.pop(context, true);
        return;
      }
    }
    if (mounted) Navigator.pop(context, saved);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final imgPath = _sysImagePath(widget.sys);
    final nums = numToTid.keys.toList()..sort();
    final info = tid != null ? terminals[tid] : null;
    double? batchTot;
    int? batchTxn; // v109: مجموع عمليات باتشات الماكينة (اقتراح لإجمالي العمليات)
    if (info != null) {
      var s = 0.0;
      var has = false;
      var tx = 0;
      var txOk = true;
      for (final x in widget.allItems) {
        if (x.counts && x.amount > 0 && x.orderNum == info.orderNum) {
          s += x.amount;
          has = true;
          if (x.txn == null) {
            txOk = false;
          } else {
            tx += x.txn!;
          }
        }
      }
      if (has) batchTot = round2(s);
      if (has && txOk && tx > 0) batchTxn = tx;
    }
    final opsSugg = <int>{
      if (widget.sys.txnAll != null) widget.sys.txnAll!,
      if (widget.sys.txn != null) widget.sys.txn!,
      if (batchTxn != null) batchTxn,
    }.toList();

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        // في السحب: الصفحة اللي قدامك بس هي اللي ترد على الرجوع
        if (widget.pager != null && widget.pager!.idx != widget.pos) return;
        if (!didPop) _leaveSystem();
      },
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: 54,
          title: Text(
            widget.pager != null && widget.pager!.widget.items.length > 1
                ? 'مراجعة صورة السيستم (${widget.pos + 1} من ${widget.pager!.widget.items.length})'
                : 'مراجعة صورة السيستم',
          ),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: _leaveSystem,
          ),
          actions: [
            IconButton(
              tooltip: tr('إعادة قراءة الترمنل'),
              icon: reading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.document_scanner_outlined),
              onPressed: reading ? null : _reRead,
            ),
            if (widget.onAsBatch != null)
              PopupMenuButton<String>(
                onSelected: (v) {
                  if (v == 'asBatch') {
                    Navigator.pop(context, false);
                    widget.onAsBatch!();
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: 'asBatch',
                    enabled: !reading,
                    child: const w.Text('دي صورة باتش'),
                  ),
                ],
              ),
          ],
        ),
        // v116: الصورة أصغر (ليها حد أقصى)، والخانات والنتيجة تحتها في كروت مرتبة بتتسكرل،
        // وأزرار «إعادة قراءة / حفظ» في شريط ثابت تحت فوق زراير الموبايل والكيبورد (مبتستخبّاش).
        body: SafeArea(
          top: false,
          child: LayoutBuilder(
            builder: (ctx, box) {
              final kb = MediaQuery.viewInsetsOf(ctx).bottom > 0;
              final imgH = box.maxHeight * (kb ? 0.22 : 0.36);
              final cs = Theme.of(ctx).colorScheme;
              Widget card(List<Widget> kids) => Container(
                margin: const EdgeInsets.only(bottom: 8),
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
                decoration: BoxDecoration(
                  color: cs.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: cs.outlineVariant),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: kids,
                ),
              );
              return Column(
                children: [
                  SizedBox(
                    height: imgH,
                    child: Container(
                      color: Colors.black,
                      width: double.infinity,
                      child: imgPath != null
                          ? ZoomableImage(
                              path: imgPath,
                              onZoom: (z) => widget.pager?.zoomed.value = z,
                            )
                          : const Center(
                              child: Text(
                                'الصورة غير موجودة',
                                style: TextStyle(color: Colors.white),
                              ),
                            ),
                    ),
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          card([
                            DropdownButtonFormField<String?>(
                              value: tid,
                              isExpanded: true,
                              decoration: const InputDecoration(
                                labelText: 'صورة سيستم ماكينة',
                                isDense: true,
                              ),
                              items: [
                                const DropdownMenuItem<String?>(
                                  value: null,
                                  child: Text('غير محدد'),
                                ),
                                for (final n in nums)
                                  DropdownMenuItem<String?>(
                                    value: numToTid[n],
                                    child: w.Text(
                                      '${machineLabel(n, terminals[numToTid[n]]!.unitName)} (${numToTid[n]})',
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                              ],
                              onChanged: (v) => setState(() => tid = v),
                            ),
                            const SizedBox(height: 10),
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  flex: 3,
                                  child: TextField(
                                    controller: amtCtl,
                                    keyboardType:
                                        const TextInputType.numberWithOptions(
                                          decimal: true,
                                        ),
                                    decoration: const InputDecoration(
                                      labelText: 'إجمالي مبالغ السيستم (ج.م)',
                                      isDense: true,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  flex: 2,
                                  child: TextField(
                                    controller: cntCtl,
                                    keyboardType: TextInputType.number,
                                    decoration: const InputDecoration(
                                      labelText: 'إجمالي العمليات',
                                      isDense: true,
                                      helperText: 'الرقم اللي فوق في الصورة',
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            // مقارنة السيستم بمجموع الباتشات + النتيجة تحت المبالغ على طول
                            ValueListenableBuilder<TextEditingValue>(
                              valueListenable: amtCtl,
                              builder: (c2, v, _) {
                                final sv = double.tryParse(
                                  v.text.replaceAll(',', '').trim(),
                                );
                                if (batchTot == null) {
                                  return const SizedBox.shrink();
                                }
                                final d = sv == null
                                    ? null
                                    : round2(batchTot - sv);
                                final m = d == null
                                    ? Colors.blueGrey
                                    : (d == 0 ? kOk : kErr);
                                return Container(
                                  margin: const EdgeInsets.only(top: 10),
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 8,
                                  ),
                                  decoration: BoxDecoration(
                                    color: _tintBg(c2, m, soft: true),
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(
                                      color: _tintBorder(c2, m).withAlpha(150),
                                    ),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Row(
                                        children: [
                                          Expanded(
                                            child: w.Text(
                                              'السيستم: ${sv == null ? '—' : _fmtMoney(sv)}',
                                              style: const TextStyle(
                                                fontSize: kFsSm,
                                              ),
                                            ),
                                          ),
                                          Expanded(
                                            child: w.Text(
                                              'مجموع باتشات الماكينة: ${_fmtMoney(batchTot)}',
                                              textAlign: TextAlign.end,
                                              style: const TextStyle(
                                                fontSize: kFsSm,
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 4),
                                      w.Text(
                                        d == null
                                            ? 'اكتب مبلغ السيستم'
                                            : (d == 0
                                                  ? 'مطابق ✓'
                                                  : '${dayDiffWord(d)} ج.م'),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          fontSize: kFsMd,
                                          fontWeight: FontWeight.w800,
                                          color: _tintFg(c2, m),
                                        ),
                                      ),
                                    ],
                                  ),
                                );
                              },
                            ),
                          ]),
                          if (opsSugg.isNotEmpty ||
                              cands.isNotEmpty ||
                              batchTot != null)
                            card([
                              const Text(
                                'اقتراحات من الصورة (دوس علشان تتكتب):',
                                style: TextStyle(fontSize: kFsSm),
                              ),
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  for (final c in cands)
                                    ActionChip(
                                      visualDensity: VisualDensity.compact,
                                      label: w.Text(_fmtMoney(c)),
                                      onPressed: () => setState(
                                        () => amtCtl.text = c.toStringAsFixed(2),
                                      ),
                                    ),
                                  // v109: مجموع باتشات الماكينة كاقتراح (انت اللي بتتأكد وتدوس «حفظ وتحديث»)
                                  if (batchTot != null &&
                                      !cands.any(
                                        (x) => (x - batchTot!).abs() < 0.005,
                                      ))
                                    ActionChip(
                                      visualDensity: VisualDensity.compact,
                                      label: w.Text(
                                        'مجموع الباتشات: ${_fmtMoney(batchTot)}',
                                      ),
                                      onPressed: () => setState(
                                        () => amtCtl.text =
                                            batchTot!.toStringAsFixed(2),
                                      ),
                                    ),
                                  for (final n in opsSugg)
                                    ActionChip(
                                      visualDensity: VisualDensity.compact,
                                      label: w.Text(
                                        n == batchTxn &&
                                                n != widget.sys.txnAll &&
                                                n != widget.sys.txn
                                            ? 'عمليات الباتشات: $n'
                                            : 'عمليات: $n',
                                      ),
                                      onPressed: () =>
                                          setState(() => cntCtl.text = '$n'),
                                    ),
                                ],
                              ),
                            ]),
                        ],
                      ),
                    ),
                  ),
                  // الشريط الثابت تحت
                  Material(
                    elevation: 6,
                    color: cs.surfaceContainer,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: reading ? null : _reRead,
                              icon: const Icon(Icons.refresh),
                              label: const FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text('إعادة قراءة الترمنل'),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: FilledButton.icon(
                              onPressed: _save,
                              icon: const Icon(Icons.save),
                              label: const Text('حفظ وتحديث'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

// v115: قلب الكارت (الباتشات ⇄ صور السيستم): دوران حوالين المحور الرأسي ~300ms، والاتجاه بيتعكس في العربي.
// الوشين فاضلين عايشين (IndexedStack) فكل وش بيرجع لنفس مكانه في السكرول.
class CardFlip extends StatefulWidget {
  final bool flipped;
  final Widget front;
  final Widget back;
  final Duration duration;
  const CardFlip({
    super.key,
    required this.flipped,
    required this.front,
    required this.back,
    this.duration = const Duration(milliseconds: 300),
  });

  @override
  State<CardFlip> createState() => _CardFlipState();
}

class _CardFlipState extends State<CardFlip>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: widget.duration,
    value: widget.flipped ? 1 : 0,
  );

  @override
  void didUpdateWidget(CardFlip old) {
    super.didUpdateWidget(old);
    if (old.flipped != widget.flipped) {
      widget.flipped ? _c.forward() : _c.reverse();
    }
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final faces = [
      KeyedSubtree(key: const ValueKey('pos2-flip-front'), child: widget.front),
      KeyedSubtree(key: const ValueKey('pos2-flip-back'), child: widget.back),
    ];
    return AnimatedBuilder(
      animation: _c,
      builder: (c, child) {
        final t = Curves.easeInOut.transform(_c.value);
        final showBack = t >= 0.5;
        final a = (showBack ? t - 1 : t) * math.pi * (rtl ? -1 : 1);
        return Transform(
          alignment: Alignment.center,
          transform: Matrix4.identity()
            ..setEntry(3, 2, 0.0012)
            ..rotateY(a),
          child: IndexedStack(
            index: showBack ? 1 : 0,
            sizing: StackFit.expand,
            children: faces,
          ),
        );
      },
    );
  }
}

class SysLine {
  final String text;
  final bool ok;
  final String? imagePath; // صورة السيستم (لو موجودة بيتفتح عند الضغط)
  final SysTotal? sys; // كائن صورة السيستم لفتح شاشة المراجعة والتعديل
  const SysLine(this.text, this.ok, {this.imagePath, this.sys});
}

class CropEditor extends StatefulWidget {
  final String path;
  final List<MergeCand> cands; // باقي الباتشات اللي ينفع تتضم جنب ده
  final void Function(CropResult?) onDone; // null = إلغاء
  final bool inline; // جوه شاشة المراجعة: من غير معاينة سفلية (النتيجة بتظهر في الصورة بعد التطبيق)
  const CropEditor({
    super.key,
    required this.path,
    required this.onDone,
    this.cands = const <MergeCand>[],
    this.inline = false,
  });

  @override
  State<CropEditor> createState() => _CropEditorState();
}

class _CropEditorState extends State<CropEditor> {
  String err = '';
  bool _tapMode = true;
  final List<Offset> _tapPoints = [];
  List<int> _tapLabels = [1, 2, 4, 3];
  String _tapError = '';
  int _pendingTurns = 0, _previewSerial = 0;
  final TransformationController _cropTransform = TransformationController();
  final List<String> _previewTemps = [];
  Uint8List? _previewBytes;
  String? prev;
  double iw = 1, ih = 1;
  List<List<double>> qs = <List<double>>[List<double>.from(kFullQuad)];
  int sel = 0; // الباتش المختار حاليًا
  bool loading = true, failed = false, autoFound = false, busy = false;
  double conf = 1.0; // ثقة التحديد التلقائي
  final List<List<List<double>>> _hist = <List<List<double>>>[]; // للتراجع

  void _snap() {
    _hist.add([for (final q in qs) List<double>.from(q)]);
    if (_hist.length > 30) _hist.removeAt(0);
  }

  void _undo() {
    if (_hist.isEmpty) return;
    setState(() {
      qs = _hist.removeLast();
      if (sel >= qs.length) sel = 0;
    });
    _schedule();
  }

  int drag = -1;
  int _seq = 0;
  List<Uint8List> outs = <Uint8List>[];
  List<String> merged = <String>[]; // مسارات الصور المضمومة
  final Map<String, List<Uint8List>> mb = <String, List<Uint8List>>{};
  Timer? _t;

  @override
  void initState() {
    super.initState();
    _init(true);
  }

  String _labelOf(String p) {
    for (final c in widget.cands) {
      if (c.path == p) return '${c.label} • ${c.sub}';
    }
    return baseName(p);
  }

  // صفحات صورة مضمومة (بقصها اليدوي لو فيه، أو التلقائي)
  Future<void> _loadMb(String p) async {
    if (mb.containsKey(p)) return;
    try {
      final l = selectedPdfPages(p);
      mb[p] = <Uint8List>[for (final f in l) File(f).readAsBytesSync()];
    } catch (_) {
      mb[p] = <Uint8List>[];
    }
  }

  Future<void> _pickMerge() async {
    final avail = widget.cands.where((c) => !merged.contains(c.path)).toList();
    if (avail.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('مفيش باتشات تانية تتضم.')));
      return;
    }
    final pick = await showModalBottomSheet<MergeCand>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(ctx).size.height * 0.75,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Padding(
                padding: EdgeInsets.all(12),
                child: Text(
                  'اختار الباتش اللي هيتضم جنب ده في الـ PDF',
                  style: TextStyle(fontWeight: FontWeight.bold),
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    for (final c in avail)
                      ListTile(
                        leading: SizedBox(
                          width: 44,
                          height: 56,
                          child: Image.file(
                            File(c.path),
                            cacheWidth: 120,
                            fit: BoxFit.cover,
                          ),
                        ),
                        title: Text(c.label),
                        subtitle: Text(c.sub),
                        onTap: () => Navigator.pop(ctx, c),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (pick == null || !mounted) return;
    setState(() => busy = true);
    await _loadMb(pick.path);
    if (!mounted) return;
    if (mb[pick.path]?.isEmpty ?? true) {
      setState(() => busy = false);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'راجع صورة الباتش المضموم واختار الأصل أو نتيجة سكنر يدوي محفوظة الأول.',
          ),
        ),
      );
      return;
    }
    setState(() {
      merged.add(pick.path);
      busy = false;
    });
  }

  @override
  void dispose() {
    _t?.cancel();
    _cropTransform.dispose();
    for (final p in _previewTemps) {
      try {
        File(p).deleteSync();
      } catch (_) {}
    }
    super.dispose();
  }

  Future<void> _init(bool useSaved) async {
    setState(() {
      loading = true;
      failed = false;
    });
    try {
      Directory('$baseDir/.scans').createSync(recursive: true);
      final record = useSaved
          ? (cropRecord(widget.path) ?? recoverableCropRecord(widget.path))
          : null;
      final saved = useSaved ? _readCropQuads(record?['quads']) : null;
      if (useSaved) _pendingTurns = (record?['turns'] as int?) ?? 0;
      var src = widget.path;
      final previewId = '${identityHashCode(this)}_${++_previewSerial}';
      if (_pendingTurns % 4 != 0) {
        src = '$baseDir/.scans/rot_$previewId.jpg';
        await fixImageAsync(widget.path, src, (_pendingTurns % 4) * 90);
        _previewTemps.add(src);
      }
      final safe = baseName(src).replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '_');
      final st = File(src).statSync();
      final dst = '$baseDir/.scans/cp_${safe}_${st.size}_$previewId.jpg';
      _previewTemps.add(dst);
      final r = await prepCropAsync(
        src,
        dst,
        saved ?? [List<double>.from(kFullQuad)],
      );
      if (!mounted) return;
      final previewBytes = File(dst).readAsBytesSync();
      await precacheImage(MemoryImage(previewBytes), context);
      if (!mounted) return;
      if (useSaved) {
        final names = mergeOf(widget.path);
        merged = [
          for (final n in names)
            for (final c in widget.cands)
              if (baseName(c.path) == n) c.path,
        ];
        for (final p in merged) {
          await _loadMb(p);
        }
      }
      if (!mounted) return;
      setState(() {
        prev = dst;
        _previewBytes = previewBytes;
        _tapMode = saved == null;
        _tapPoints.clear();
        _tapLabels = [1, 2, 4, 3];
        _tapError = '';
        _cropTransform.value = Matrix4.identity();
        iw = (r['w'] as int).toDouble();
        ih = (r['h'] as int).toDouble();
        qs = [
          for (final q in (r['qs'] as List))
            [for (final v in (q as List)) (v as num).toDouble()],
        ];
        sel = 0;
        autoFound = r['auto'] == true;
        conf = (r['conf'] as num?)?.toDouble() ?? 1.0;
        loading = false;
      });
      _refreshPreview();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        loading = false;
        failed = true;
        err = e.toString();
      });
    }
  }

  void _schedule() {
    _t?.cancel();
    _t = Timer(const Duration(milliseconds: 150), _refreshPreview);
  }

  Future<void> _refreshPreview() async {
    final p = prev;
    if (p == null || widget.inline)
      return; // جوه المراجعة مفيش معاينة سفلية: مفيش داعي نحسبها
    final qq = _sortQuads(qs);
    final my = ++_seq;
    setState(() => busy = true);
    final b = await warpPreviewAsync(p, qq);
    if (!mounted || my != _seq) return;
    setState(() {
      outs = b;
      busy = false;
    });
  }

  void _addBatch() {
    if (qs.length >= 4) return;
    _snap();
    // باتش جديد صغير في نص الصورة، وإنت تسحب أركانه
    setState(() {
      qs.add(List<double>.from(kFullQuad));
      sel = qs.length - 1;
      _tapMode = true;
      _tapPoints.clear();
      _tapError = '';
      _cropTransform.value = Matrix4.identity();
    });
    _schedule();
  }

  void _removeBatch() {
    if (qs.length <= 1) return;
    _snap();
    setState(() {
      qs.removeAt(sel);
      sel = 0;
      _tapMode = false;
      _tapPoints.clear();
      _tapError = '';
      _tapLabels = [1, 2, 4, 3];
      _cropTransform.value = Matrix4.identity();
    });
    _schedule();
  }

  // Draft rotation only. Cancel leaves source and its saved selection untouched.
  Future<void> _rotate() async {
    _pendingTurns = (_pendingTurns + 1) % 4;
    await _init(false);
  }

  void _restartTap() {
    _snap();
    setState(() {
      _tapMode = true;
      _tapPoints.clear();
      _tapError = '';
      _cropTransform.value = Matrix4.identity();
    });
  }

  void _fullTap() {
    _snap();
    setState(() {
      qs[sel] = List<double>.from(kFullQuad);
      _tapMode = false;
      _tapPoints.clear();
      _tapLabels = [1, 2, 4, 3];
      _tapError = '';
      _cropTransform.value = Matrix4.identity();
    });
    _schedule();
  }

  void _addTap(Offset p) {
    if (_tapPoints.any((a) => (a - p).distance < .02)) {
      setState(
        () => _tapError = 'النقطة قريبة من نقطة موجودة. اختار زاوية تانية.',
      );
      return;
    }
    setState(() {
      _tapPoints.add(p);
      _tapError = '';
    });
    if (_tapPoints.length == 4) {
      final q = orderManualCropPoints(_tapPoints);
      if (q == null) {
        setState(() {
          _tapPoints.removeLast();
          _tapError = 'النقطة الأخيرة مش بتكمل إطار صالح. جرّب الزاوية تاني.';
        });
        return;
      }
      _snap();
      setState(() {
        qs[sel] = q;
        _tapLabels = [
          for (var i = 0; i < 4; i++)
            _tapPoints.indexWhere(
                  (p) => (p - Offset(q[i * 2], q[i * 2 + 1])).distance < .00001,
                ) +
                1,
        ];
        _tapMode = false;
        _cropTransform.value = Matrix4.identity();
      });
      _schedule();
    }
  }

  @override
  Widget build(BuildContext context) {
    final editor = LayoutBuilder(
      builder: (c, box) {
        final sc = math.min(
          math.max(1.0, box.maxWidth - 36) / iw,
          math.max(1.0, box.maxHeight - 36) / ih,
        );
        final dw = iw * sc, dh = ih * sc;
        final ox = (box.maxWidth - dw) / 2, oy = (box.maxHeight - dh) / 2;
        Offset pt(int b, int i) =>
            Offset(ox + qs[b][2 * i] * dw, oy + qs[b][2 * i + 1] * dh);
        return InteractiveViewer(
          transformationController: _cropTransform,
          minScale: 1,
          maxScale: 5,
          panEnabled: _tapMode,
          scaleEnabled: _tapMode,
          child: SizedBox(
            width: box.maxWidth,
            height: box.maxHeight,
            child: GestureDetector(
              key: const ValueKey('manual-crop-surface'),
              behavior: HitTestBehavior.opaque,
              onTapUp: _tapMode
                  ? (d) {
                      final x = (d.localPosition.dx - ox) / dw,
                          y = (d.localPosition.dy - oy) / dh;
                      if (x >= 0 && x <= 1 && y >= 0 && y <= 1)
                        _addTap(Offset(x, y));
                    }
                  : null,
              onPanStart: _tapMode
                  ? null
                  : (d) {
                      _tapPoints.clear();
                      _snap();
                      var bestB = -1, bestI = -1;
                      var bd = 60.0;
                      for (var b = 0; b < qs.length; b++) {
                        for (var i = 0; i < 4; i++) {
                          final dd = (pt(b, i) - d.localPosition).distance;
                          // لو دايرتين متقاربين نفضّل الباتش المختار
                          if (dd < bd || (dd == bd && b == sel)) {
                            bd = dd;
                            bestB = b;
                            bestI = i;
                          }
                        }
                      }
                      if (bestB < 0) {
                        // مش على ركن: لو جوه إطار باتش نحرّكه كله
                        for (final b in <int>[
                          sel,
                          for (var k = 0; k < qs.length; k++)
                            if (k != sel) k,
                        ]) {
                          final xs = [for (var i = 0; i < 4; i++) pt(b, i).dx];
                          final ys = [for (var i = 0; i < 4; i++) pt(b, i).dy];
                          final lp = d.localPosition;
                          if (lp.dx >= xs.reduce(math.min) &&
                              lp.dx <= xs.reduce(math.max) &&
                              lp.dy >= ys.reduce(math.min) &&
                              lp.dy <= ys.reduce(math.max)) {
                            drag = -2;
                            setState(() => sel = b);
                            return;
                          }
                        }
                      }
                      drag = bestI;
                      if (bestB >= 0) setState(() => sel = bestB);
                    },
              onPanUpdate: _tapMode
                  ? null
                  : (d) {
                      if (drag == -2) {
                        final q = qs[sel];
                        var dx = d.delta.dx / dw, dy = d.delta.dy / dh;
                        for (var i = 0; i < 4; i++) {
                          dx = dx < 0
                              ? math.max(dx, -q[2 * i])
                              : math.min(dx, 1.0 - q[2 * i]);
                          dy = dy < 0
                              ? math.max(dy, -q[2 * i + 1])
                              : math.min(dy, 1.0 - q[2 * i + 1]);
                        }
                        setState(() {
                          for (var i = 0; i < 4; i++) {
                            q[2 * i] += dx;
                            q[2 * i + 1] += dy;
                          }
                        });
                        return;
                      }
                      if (drag < 0) return;
                      setState(() {
                        qs[sel][2 * drag] = _cd(
                          (d.localPosition.dx - ox) / dw,
                          0.0,
                          1.0,
                        );
                        qs[sel][2 * drag + 1] = _cd(
                          (d.localPosition.dy - oy) / dh,
                          0.0,
                          1.0,
                        );
                      });
                    },
              onPanEnd: _tapMode
                  ? null
                  : (_) {
                      if (drag >= 0 || drag == -2) _schedule();
                      drag = -1;
                    },
              child: Stack(
                children: [
                  Positioned(
                    left: ox,
                    top: oy,
                    width: dw,
                    height: dh,
                    child: Image.memory(
                      _previewBytes!,
                      fit: BoxFit.fill,
                      gaplessPlayback: true,
                    ),
                  ),
                  Positioned.fill(
                    child: CustomPaint(
                      painter: _CropPainter(
                        [
                          for (var b = 0; b < qs.length; b++)
                            [for (var i = 0; i < 4; i++) pt(b, i)],
                        ],
                        sel,
                        hideSelected: _tapMode,
                        labels: _tapLabels,
                        colors: Theme.of(context).colorScheme,
                        labelStyle: Theme.of(context).textTheme.labelLarge!
                            .copyWith(
                              color: Theme.of(context).colorScheme.onPrimary,
                              fontSize: kFsMd,
                              fontWeight: FontWeight.bold,
                            ),
                      ),
                    ),
                  ),
                  if (_tapMode)
                    Positioned.fill(
                      child: IgnorePointer(
                        child: CustomPaint(
                          painter: _TapPointsPainter(
                            [
                              for (final p in _tapPoints)
                                Offset(ox + p.dx * dw, oy + p.dy * dh),
                            ],
                            Theme.of(context).textTheme.labelLarge!.copyWith(
                              color: Theme.of(context).colorScheme.onPrimary,
                              fontSize: kFsMd,
                              fontWeight: FontWeight.bold,
                            ),
                            Theme.of(context).colorScheme,
                          ),
                        ),
                      ),
                    ),
                  // عدسة: بتكبّر المنطقة تحت صباعك وإنت بتسحب الركن (بتتحط في الجنب البعيد عن الصباع)
                  if (drag >= 0)
                    Builder(
                      builder: (_) {
                        const ls = 120.0, zoom = 3.0;
                        final fp = pt(sel, drag);
                        final left = fp.dx < box.maxWidth / 2
                            ? box.maxWidth - ls - 8
                            : 8.0;
                        final top = fp.dy < box.maxHeight / 2
                            ? box.maxHeight - ls - 8
                            : 8.0;
                        return Positioned(
                          left: left,
                          top: top,
                          width: ls,
                          height: ls,
                          child: IgnorePointer(
                            child: Container(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(
                                  color: Theme.of(context).colorScheme.primary,
                                  width: 3,
                                ),
                                color: Theme.of(context)
                                    .colorScheme
                                    .surfaceContainerHighest,
                              ),
                              child: ClipOval(
                                child: Stack(
                                  children: [
                                    Positioned(
                                      left: ls / 2 - (fp.dx - ox) * zoom,
                                      top: ls / 2 - (fp.dy - oy) * zoom,
                                      width: dw * zoom,
                                      height: dh * zoom,
                                      child: Image.memory(
                                        _previewBytes!,
                                        fit: BoxFit.fill,
                                        gaplessPlayback: true,
                                      ),
                                    ),
                                    Center(
                                      child: Icon(
                                        Icons.add,
                                        color: Theme.of(context)
                                            .colorScheme
                                            .error,
                                        size: 22,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );

    return loading
        ? const Center(child: CircularProgressIndicator())
        : failed
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                'مقدرتش أفتح الصورة.\n$err',
                textAlign: TextAlign.center,
              ),
            ),
          )
        : Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
                child: Text(
                  _tapError.isNotEmpty
                      ? _tapError
                      : _tapMode
                      ? 'اضغط على زوايا الباتش بأي ترتيب. ${_tapPoints.length} من 4. بإصبعين تقدر تكبّر وتحرك الصورة.'
                      : 'اكتمل التحديد 4 من 4. اسحب الدواير للتظبيط، أو اختار تحديد جديد.',
                  style: const TextStyle(fontSize: kFsSm),
                ),
              ),
              if (merged.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                  child: Wrap(
                    spacing: 6,
                    children: [
                      for (final p in merged)
                        Chip(
                          label: Text(
                            '➕ ${_labelOf(p)}',
                            style: const TextStyle(fontSize: kFsSm),
                          ),
                          visualDensity: VisualDensity.compact,
                          onDeleted: () => setState(() => merged.remove(p)),
                        ),
                    ],
                  ),
                ),
              Expanded(flex: 7, child: editor),
              if (!widget.inline) ...[
                const Divider(height: 1),
                Expanded(
                  flex: 3,
                  child: Container(
                    color: Theme.of(context).colorScheme.surfaceContainerLow,
                    width: double.infinity,
                    child: Stack(
                      children: [
                        Positioned.fill(
                          child: outs.isEmpty
                              ? const Center(child: CircularProgressIndicator())
                              : InteractiveViewer(
                                  maxScale: 5,
                                  child: Row(
                                    children: [
                                      for (final o in outs)
                                        Expanded(
                                          child: Padding(
                                            padding: const EdgeInsets.all(2),
                                            child: Image.memory(
                                              o,
                                              fit: BoxFit.contain,
                                              gaplessPlayback: true,
                                            ),
                                          ),
                                        ),
                                      for (final p in merged)
                                        for (final o
                                            in mb[p] ?? const <Uint8List>[])
                                          Expanded(
                                            child: Padding(
                                              padding: const EdgeInsets.all(2),
                                              child: Image.memory(
                                                o,
                                                fit: BoxFit.contain,
                                                gaplessPlayback: true,
                                                cacheWidth: 900,
                                              ),
                                            ),
                                          ),
                                    ],
                                  ),
                                ),
                        ),
                        if (busy && outs.isNotEmpty)
                          const Positioned(
                            top: 6,
                            right: 6,
                            child: SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ],
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 10, 10),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      alignment: WrapAlignment.center,
                      children: [
                        OutlinedButton.icon(
                          onPressed: _rotate,
                          icon: const Icon(Icons.rotate_right),
                          label: const Text('تدوير'),
                        ),
                        OutlinedButton.icon(
                          onPressed: qs.length < 4 ? _addBatch : null,
                          icon: const Icon(Icons.add),
                          label: const Text('إضافة باتش'),
                        ),
                        OutlinedButton.icon(
                          onPressed: qs.length > 1 ? _removeBatch : null,
                          icon: const Icon(Icons.delete_outline),
                          label: Text('حذف باتش ${sel + 1}'),
                        ),
                        OutlinedButton.icon(
                          onPressed: widget.cands.isEmpty ? null : _pickMerge,
                          icon: const Icon(Icons.call_merge),
                          label: const Text('ضم باتش من صورة تانية'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _tapPoints.isNotEmpty
                              ? () => setState(() {
                                  _tapMode = true;
                                  _tapPoints.removeLast();
                                  _tapError = '';
                                  _cropTransform.value = Matrix4.identity();
                                })
                              : (_tapMode || _hist.isEmpty ? null : _undo),
                          icon: const Icon(Icons.undo),
                          label: Text(
                            _tapPoints.isNotEmpty ? 'تراجع عن نقطة' : 'تراجع',
                          ),
                        ),
                        OutlinedButton(
                          onPressed: _restartTap,
                          child: const Text('تحديد جديد'),
                        ),
                        OutlinedButton(
                          onPressed: _fullTap,
                          child: const Text('الصورة كلها'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        OutlinedButton(
                          onPressed: () => widget.onDone(null),
                          child: const Text('إلغاء'),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton(
                            onPressed: _tapMode || err.isNotEmpty
                                ? null
                                : () => widget.onDone(
                                    CropResult(_sortQuads(qs), [
                                      for (final p in merged) baseName(p),
                                    ], turns: _pendingTurns),
                                  ),
                            child: const Text('تطبيق على الـ PDF'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          );
  }
}

class _TapPointsPainter extends CustomPainter {
  final List<Offset> points;
  final TextStyle labelStyle;
  final ColorScheme colors;
  _TapPointsPainter(this.points, this.labelStyle, this.colors);
  @override
  void paint(Canvas c, Size size) {
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      c.drawCircle(p, 15, Paint()..color = colors.primary);
      c.drawCircle(
        p,
        15,
        Paint()
          ..color = colors.onPrimary
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
      final t = TextPainter(
        text: TextSpan(text: '${i + 1}', style: labelStyle),
        textDirection: TextDirection.ltr,
      )..layout();
      t.paint(c, p - Offset(t.width / 2, t.height / 2));
    }
  }

  @override
  bool shouldRepaint(covariant _TapPointsPainter old) => true;
}

class _CropPainter extends CustomPainter {
  final List<List<Offset>> quads; // لكل باتش: tl, tr, bl, br
  final int sel;
  final bool hideSelected;
  final List<int>? labels;
  final TextStyle labelStyle;
  final ColorScheme colors;
  _CropPainter(
    this.quads,
    this.sel, {
    this.hideSelected = false,
    this.labels,
    required this.colors,
    required this.labelStyle,
  });

  @override
  void paint(Canvas canvas, Size size) {
    for (var b = 0; b < quads.length; b++) {
      if (hideSelected && b == sel) continue;
      final p = quads[b];
      final col = b == sel ? colors.primary : colors.secondary;
      final path = Path()
        ..moveTo(p[0].dx, p[0].dy)
        ..lineTo(p[1].dx, p[1].dy)
        ..lineTo(p[3].dx, p[3].dy)
        ..lineTo(p[2].dx, p[2].dy)
        ..close();
      canvas.drawPath(path, Paint()..color = col.withOpacity(0.13));
      canvas.drawPath(
        path,
        Paint()
          ..color = col
          ..style = PaintingStyle.stroke
          ..strokeWidth = b == sel ? 2.5 : 1.8,
      );
      for (final o in p) {
        canvas.drawCircle(o, 14, Paint()..color = colors.primary);
        canvas.drawCircle(
          o,
          14,
          Paint()
            ..color = colors.onPrimary
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2.5,
        );
        final i = p.indexOf(o), n = (labels ?? const [1, 2, 4, 3])[i];
        final text = TextPainter(
          text: TextSpan(text: '$n', style: labelStyle),
          textDirection: TextDirection.ltr,
        )..layout();
        text.paint(canvas, o - Offset(text.width / 2, text.height / 2));
      }
      if (quads.length > 1) {
        final c = Offset(
          (p[0].dx + p[1].dx + p[2].dx + p[3].dx) / 4,
          (p[0].dy + p[1].dy + p[2].dy + p[3].dy) / 4,
        );
        final tp = TextPainter(
          text: TextSpan(
            text: '${b + 1}',
            style: TextStyle(
              color: col,
              fontSize: kFsXl,
              fontWeight: FontWeight.bold,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        tp.paint(canvas, c - Offset(tp.width / 2, tp.height / 2));
      }
    }
  }

  @override
  bool shouldRepaint(covariant _CropPainter old) => true;
}

class ReviewPage extends StatefulWidget {
  final List<ReceiptItem> items;
  final List<ReceiptItem>? allItems; // كل الإيصالات (لحساب رقم الباتش الإضافي)
  final List<SysTotal> systems;
  final bool single; // فتحناها من القلم: الحفظ بيقفل الشاشة (والسحب يمين/شمال بيتنقل بين الباتشات)
  final int initialIndex;
  final SysLine? Function(ReceiptItem)?
  sysLineOf; // سطر مطابقة السيستم (من التقفيل)
  final void Function(ReceiptItem)? onAsSystem; // v109: «دي صورة سيستم» من ⋮ الشاشة
  const ReviewPage({
    super.key,
    required this.items,
    this.allItems,
    this.systems = const [],
    this.single = false,
    this.initialIndex = 0,
    this.sysLineOf,
    this.onAsSystem,
  });

  @override
  State<ReviewPage> createState() => _ReviewPageState();
}

class _ReviewPageState extends State<ReviewPage> {
  int idx = 0;
  bool changed = false;
  int rev = 0; // بيتغير لما الصورة تتدوّر علشان تتحدّث
  final done = <ReceiptItem>{};
  late TextEditingController amt;
  int? order;
  late PageController _pc;
  final ValueNotifier<bool> _zoomed = ValueNotifier<bool>(false);
  // الباتشات بعد القص اليدوي (لكل صورة): بتتعرض في المراجعة بدل الصورة الأصلية، وبتتحدّث أول ما تحفظ القص
  final Map<String, List<String>> _cropPages = <String, List<String>>{};
  bool showOrig = false;
  bool _manualBusy = false;
  final Map<String, String> _pdfChoiceNotes = {};

  final Map<String, Map<String, dynamic>> _drafts = {};
  ReceiptItem get item => widget.items[idx];
  void _stash() {
    _drafts[item.path] = {'amount': amt.text, 'order': order};
  }

  Future<void> _leave() async {
    if (_manualBusy) return;
    _stash();
    final dirtyItems = widget.items.where((x) {
      final d = _drafts[x.path];
      return d != null &&
          (d['amount'] != (x.amount > 0 ? x.amount.toStringAsFixed(2) : '') ||
              d['order'] != x.orderNum);
    }).toList();
    if (dirtyItems.isNotEmpty) {
      final choice = await showDialog<int>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('تحفظ التعديل؟'),
          content: const Text('المبلغ أو الماكينة اتغيروا. احفظ قبل الرجوع.'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, 0),
              child: const Text('إلغاء الرجوع'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(c, 1),
              child: const Text('تجاهل التعديل'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, 2),
              child: const Text('حفظ ورجوع'),
            ),
          ],
        ),
      );
      if (!mounted || choice == null || choice == 0) return;
      if (choice == 2) {
        for (final x in dirtyItems) {
          final d = _drafts[x.path]!;
          final value = double.tryParse(
            (d['amount'] as String).replaceAll(',', '.'),
          );
          if (value == null || value <= 0) {
            final at = widget.items.indexOf(x);
            go(at);
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('كمّل المبلغ الصحيح قبل الحفظ')),
            );
            return;
          }
        }
        final old = idx;
        for (final x in dirtyItems) {
          idx = widget.items.indexOf(x);
          load();
          save(next: false, close: false);
        }
        idx = old;
        load();
      }
    }
    if (!mounted) return;
    Navigator.pop(context, changed);
  }

  Future<void> _openSystem() async {
    var system = widget.sysLineOf?.call(item)?.sys;
    if (system == null) {
      system = await showModalBottomSheet<SysTotal>(
        context: context,
        isScrollControlled: true,
        builder: (c) => SafeArea(
          child: SizedBox(
            height: 400,
            child: ListView(
              children: [
                const ListTile(title: Text('اختار صورة السيستم المطابقة')),
                for (final x in widget.systems)
                  ListTile(
                    leading: const Icon(Icons.image_outlined),
                    title: Text(x.file),
                    subtitle: Text(
                      'ماكينة ${x.tid == null ? 'غير معروفة' : terminals[x.tid]?.orderNum} • ${x.date ?? 'تاريخ غير معروف'} • ${x.amount?.toStringAsFixed(2) ?? 'مبلغ غير مقروء'}',
                    ),
                    onTap: () => Navigator.pop(c, x),
                  ),
                if (widget.systems.isEmpty)
                  const ListTile(title: Text('مفيش صور سيستم في الفحص الحالي')),
              ],
            ),
          ),
        ),
      );
    }
    if (system == null || !mounted) return;
    final result = await Navigator.push<bool>(
      context,
      MaterialPageRoute(
        builder: (_) => SysReviewPage(
          sys: system!,
          allItems: widget.allItems ?? widget.items,
        ),
      ),
    );
    if (result == true && mounted) {
      changed = true;
      setState(() {});
    }
  }

  Future<void> _useOriginal() async {
    if (_manualBusy) return;
    if (!saveCrop(item.path, null, original: true, mergeNames: <String>[])) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('تعذّر حفظ اختيار الأصل. الاختيار السابق ما اتغيّرش.'),
        ),
      );
      return;
    }
    saveMerge(item.path, <String>[]);

    _cropPages.remove(item.path);
    changed = true;
    showOrig = false;
    await _loadCropView(item.path);
  }

  Future<void> _loadCropView(String p) async {
    final selected = pdfImageSelection(p);
    final pages = List<String>.from(selected.pages);
    final issues = <String>[if (selected.issue != null) selected.issue!];
    for (final n in mergeOf(p)) {
      ReceiptItem? found;
      for (final x in (widget.allItems ?? widget.items)) {
        if (baseName(x.path) == n) {
          found = x;
          break;
        }
      }
      if (found == null) {
        issues.add('صورة مضمومة مش موجودة: $n');
        continue;
      }
      final other = pdfImageSelection(found.path);
      if (other.needsChoice) {
        issues.add('$n: ${other.issue}');
      } else {
        pages.addAll(other.pages);
      }
    }
    if (!mounted) return;
    setState(() {
      if (issues.isEmpty) {
        _cropPages[p] = pages;
        _pdfChoiceNotes.remove(p);
      } else {
        _cropPages.remove(p);
        _pdfChoiceNotes[p] = issues.join('\n');
      }
      if (item.path == p) showOrig = false;
      rev++;
    });
  }

  @override
  void initState() {
    super.initState();
    idx = widget.initialIndex.clamp(0, widget.items.length - 1).toInt();
    _pc = PageController(initialPage: idx);
    amt = TextEditingController();
    load();
  }

  @override
  void dispose() {
    amt.dispose();
    _pc.dispose();
    _zoomed.dispose();
    super.dispose();
  }

  void load() {
    amt.text = item.amount > 0 ? item.amount.toStringAsFixed(2) : '';
    order = item.orderNum;
    final draft = _drafts[item.path];
    if (draft != null) {
      amt.text = draft['amount'] as String;
      order = draft['order'] as int?;
    }
    if (!_cropPages.containsKey(item.path)) _loadCropView(item.path);
  }

  void go(int i) {
    if (i < 0 || i >= widget.items.length) return;
    if (_pc.hasClients) {
      // onPageChanged بيحدّث idx والنموذج
      _pc.animateToPage(
        i,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
      );
    } else {
      setState(() {
        idx = i;
        load();
      });
    }
  }

  void save({bool next = true, bool close = true}) {
    if (_manualBusy) return;
    final v = double.tryParse(amt.text.replaceAll(',', '.'));
    if (v == null || v <= 0) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('اكتب مبلغ صحيح.')));
      return;
    }
    final it = item;
    it.amount = round2(v);
    it.batches = [it.amount];
    it.ok = true;
    it.alt = null;
    if (it.ignoredDoc) keepIgnored(it);
    it.how = 'manual';
    it.unusual = null;
    it.reprintSummary = false;
    it.missingBatchClosed = false;
    if (order != null) {
      it.orderNum = order;
      it.tid = numToTid[order];
      it.row = terminals[it.tid]!.excelRow;
      it.unitName = terminals[it.tid]!.unitName;
    }
    saveFix(it);
    amt.text = it.amount.toStringAsFixed(2);
    changed = true;
    _drafts.remove(it.path);
    done.add(it);
    if (widget.single && close) {
      _leave();
    } else if (next && idx < widget.items.length - 1) {
      go(idx + 1);
    } else {
      setState(() {});
    }
  }

  // صورة متجاهلة: ادخلها كباتش، أو تجاهلها نهائي
  void resolveIgnored(bool keep) {
    final it = item;
    if (keep) {
      keepIgnored(it);
      changed = true;
      setState(() {});
      return;
    }
    it.ignoredDoc = false;
    it.userExcluded = true;
    it.ign = 'drop';
    saveFix(it);
    changed = true;
    _drafts.remove(it.path);
    done.add(it);
    if (widget.single) {
      Navigator.pop(context, true);
    } else if (idx < widget.items.length - 1) {
      go(idx + 1);
    } else {
      setState(() {});
    }
  }

  // تاريخ مختلف: سيبه بتاريخه، أو انقله لتاريخ الأغلب
  void resolveDate(bool toMain) {
    final it = item;
    if (toMain && it.dateMain != null) it.date = it.dateMain;
    it.dateFix = it.date;
    it.dateOdd = false;
    saveFix(it);
    changed = true;
    _drafts.remove(it.path);
    done.add(it);
    if (widget.single) {
      Navigator.pop(context, true);
    } else if (idx < widget.items.length - 1) {
      go(idx + 1);
    } else {
      setState(() {});
    }
  }

  // قرار الإيصال المشكوك إنه مكرر: استبعده، أو احتسبه كباتش إضافي
  void resolveDup(bool keep) {
    final it = item;
    final all = widget.allItems ?? widget.items;
    if (keep) {
      keepAsExtraBatch(it, all);
    } else {
      it.dupSuspect = false;
      it.userExcluded = true;
      it.dupDecision = 'drop';
      saveFix(it);
    }
    changed = true;
    _drafts.remove(it.path);
    done.add(it);
    if (widget.single) {
      Navigator.pop(context, true);
    } else if (idx < widget.items.length - 1) {
      go(idx + 1);
    } else {
      setState(() {});
    }
  }

  // قص يدوي: بيفتح محرّر القص جوه نفس الشاشة (من غير ما يفتح صفحة تانية)
  bool cropMode = false;
  List<MergeCand> cropCands = <MergeCand>[];
  int _cropSigBefore = 0;

  int _sigOf(String p) {
    try {
      final st = File(p).statSync();
      return st.size ^ st.modified.millisecondsSinceEpoch;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _restoreSavedManual() async {
    if (_manualBusy) return;
    final p = item.path, pages = recoverableManualPages(p);
    if (pages.isEmpty) return;
    final source = sourceIdentity(p), modified = File(p).statSync().modified;
    final yes = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('استرجاع السكنر المحفوظ'),
        content: SizedBox(
          width: 340,
          height: 420,
          child: Column(
            children: [
              const Text(
                'دي النتيجة المحفوظة، مش سكنر جديد. راجعها قبل استخدامها لنفس الباتش.',
              ),
              const SizedBox(height: 8),
              Expanded(
                child: PageView.builder(
                  itemCount: pages.length,
                  itemBuilder: (c, i) => Column(
                    children: [
                      Text('صورة ${i + 1} من ${pages.length}'),
                      Expanded(
                        child: InteractiveViewer(
                          maxScale: 6,
                          child: Image.file(
                            File(pages[i]),
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('استخدام النتيجة المحفوظة'),
          ),
        ],
      ),
    );
    if (yes != true || !mounted) return;
    if (sourceIdentity(p) != source ||
        File(p).statSync().modified != modified ||
        !restoreSavedManualSelection(p)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('الصورة أو النتيجة اتغيّرت. راجع الاختيار من جديد.'),
        ),
      );
      return;
    }
    changed = true;
    await _loadCropView(p);
    if (mounted) setState(() => rev++);
  }

  void cropBatch() {
    if (_manualBusy) return;
    final me = item;
    final cands = <MapEntry<int, MergeCand>>[];
    for (final x in (widget.allItems ?? widget.items)) {
      if (identical(x, me) ||
          x.path == me.path ||
          x.skip ||
          !File(x.path).existsSync())
        continue;
      final lab = x.orderNum != null
          ? machineLabel(x.orderNum, x.unitName)
          : (x.unitName ?? '؟');
      final rank = (me.orderNum != null && x.orderNum == me.orderNum)
          ? 0
          : 1; // نفس الماكينة الأول
      cands.add(
        MapEntry(
          rank * 1000 + (x.orderNum ?? 999),
          MergeCand(
            x.path,
            lab,
            x.amount > 0
                ? '${x.amount.toStringAsFixed(2)} ج.م'
                : 'مبلغ غير مقروء',
          ),
        ),
      );
    }
    cands.sort((a, b) => a.key.compareTo(b.key));
    _cropSigBefore = _sigOf(me.path);
    setState(() {
      cropCands = [for (final e in cands) e.value];
      cropMode = true;
    });
  }

  Future<void> _finishCrop(CropResult? r) async {
    if (r?.quads != null && r!.quads!.any((q) => !safeCropQuad(q, 1, 1))) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'حدود القص متقاطعة أو غير صالحة. ظبط الأركان أو استخدم الأصل كامل.',
          ),
        ),
      );
      return;
    }
    final p = item.path;
    // الـ PageView اتشال وقت القص: نعمل controller جديد على الباتش الحالي
    _pc.dispose();
    _pc = PageController(initialPage: idx);
    final rotated = _sigOf(p) != _cropSigBefore;
    if (rotated) {
      await FileImage(File(p)).evict();
      imageCache.clear();
      changed = true;
    }
    if (!mounted) return;
    setState(() {
      cropMode = false;
      if (rotated) rev++;
    });
    if (r == null) {
      await _loadCropView(p);
      return;
    }
    if (r.clear) {
      if (!saveCrop(p, null, original: true, mergeNames: <String>[])) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('تعذّر حفظ اختيار الصورة المستلمة.')),
        );
        return;
      }
      saveMerge(p, null);
      changed = true;
      await _loadCropView(p);
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'اتمسح الاختيار اليدوي والضم. الـ PDF هيستخدم الصورة المستلمة من غير سكنر.',
            ),
          ),
        );
      return;
    }
    if (r.quads == null) return;
    setState(() => _manualBusy = true);
    var created = <String>[];
    var saved = false;
    try {
      final source = sourceIdentity(p);
      final modified = File(p).statSync().modified.microsecondsSinceEpoch;
      created = await scanReceiptAsync(
        p,
        manual: r.quads,
        userRequested: true,
        turns: r.turns,
      );
      if (!mounted ||
          sourceIdentity(p) != source ||
          File(p).statSync().modified.microsecondsSinceEpoch != modified) {
        throw StateError('الصورة اتغيّرت أو المراجعة اتقفلت قبل الحفظ.');
      }
      if (!saveCrop(
        p,
        r.quads,
        pages: created,
        mergeNames: r.merged,
        turns: r.turns,
      )) {
        throw StateError('تعذّر حفظ نتيجة السكنر. الاختيار السابق لسه محفوظ.');
      }
      saved = true;
      saveMerge(p, r.merged);
      changed = true;
      await _loadCropView(p);
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'اتحفظت نتيجة السكنر اليدوي (${created.length} صورة). الـ PDF هيستخدمها زي ما هي من غير سكنر تاني.',
            ),
          ),
        );
      // v106: المبلغ يتقرا من نتيجة السكنر (صفحة واحدة) ويتحط في الخانة، وانت اللي بتدوس «حفظ»
      if (created.length == 1) await _readEditedAmount(created.first);
    } catch (e) {
      if (!saved)
        for (final f in created) {
          try {
            File(f).deleteSync();
          } catch (_) {}
        }
      if (mounted)
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('السكنر اليدوي ما اتحفظش: $e')));
    } finally {
      if (mounted) setState(() => _manualBusy = false);
    }
  }

  Future<void> _readEditedAmount(String page) async {
    final it = item;
    final rec = TextRecognizer(script: TextRecognitionScript.latin);
    try {
      Directory(tmpDir).createSync(recursive: true);
      final er = await readBatchImage(page, rec, '$tmpDir/rv_ed_enh.jpg');
      if (er.a.val <= 0) return;
      applyEditedRead(it, er);
      if (it.key.isNotEmpty) {
        await loadScanCache();
        final prev = _scanCache[it.key];
        final rot = prev is Map ? prev['rot'] : null;
        _cachePut(it.key, {
          ..._receiptToCache(it, rot is int ? rot : null),
          'g96': true,
          'ed': sourceIdentity(page),
        });
        await saveScanCache();
      }
      changed = true;
      _dbg('EDITED_READ(review) ${it.key} amt=${it.amount}');
      if (!mounted || !identical(item, it)) return;
      setState(() {
        amt.text = it.amount.toStringAsFixed(2);
        if (it.orderNum != null) order = it.orderNum;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            'المبلغ اتقرا من نتيجة السكنر: ${it.amount.toStringAsFixed(2)} ج.م — راجعه ودوس «حفظ».',
          ),
        ),
      );
    } catch (_) {
    } finally {
      await rec.close();
    }
  }

  Future<void> rotate() async {
    if (_manualBusy) return;
    try {
      final merged = mergeOf(item.path);
      if (!await fixImageAsync(item.path, item.path, 90)) {
        throw StateError('التدوير ما اكتملش.');
      }
      if (!saveCrop(item.path, null, original: true, mergeNames: merged)) {
        throw StateError(
          'الصورة اتدوّرت لكن تعذّر حفظ اختيارها للـ PDF. راجع الاختيار.',
        );
      }
      _cropPages.remove(item.path);
      await FileImage(File(item.path)).evict();
      imageCache.clear();
      changed = true;
      setState(() => rev++);
      await _loadCropView(item.path);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('مقدرتش أدوّر الصورة.')));
    }
  }

  // ملخص المشاكل في أول الشاشة: اللي ملهوش بلوك قرار تحته + مطابقة السيستم، أو "مفيش مشاكل"
  Widget _problemsBox(ReceiptItem it) {
    final bad = <String>[];
    if (it.reprintSummary) {
      bad.add(
        _l(
          context,
          '🚨 الإيصال REPRINT أو SUMMARY (ممكن يكون مكرر)',
          '🚨 Receipt is REPRINT or SUMMARY (may be a duplicate)',
        ),
      );
    } else if (it.missingBatchClosed && !it.ignoredDoc) {
      bad.add(
        _l(
          context,
          '⚠️ مش مكتوب BATCH CLOSED SUCCESSFULLY - اتأكد منه',
          '⚠️ BATCH CLOSED SUCCESSFULLY is missing - verify',
        ),
      );
    }
    if (!it.userExcluded && !it.ignoredDoc) {
      if (it.amount <= 0) {
        bad.add(_l(context, '⚠️ المبلغ غير مقروء', '⚠️ Amount not readable'));
      } else if (!it.ok) {
        bad.add(
          _l(
            context,
            '⚠️ المبلغ المقروء محتاج تأكيد',
            '⚠️ Read amount needs confirmation',
          ),
        );
      }
      if (it.row == null)
        bad.add(_l(context, '⚠️ الوحدة غير معروفة', '⚠️ Unit unknown'));
    }
    final sl = (it.ignoredDoc || it.userExcluded)
        ? null
        : widget.sysLineOf?.call(it);
    final good = !it.needsReview && bad.isEmpty && (sl == null || sl.ok);
    final lines = <Widget>[
      for (final b in bad)
        Text(
          b,
          style: TextStyle(color: _tintFg(context, kReviewTone), fontSize: kFsMd),
        ),
      if (sl != null)
        InkWell(
          onTap: sl.sys != null
              ? () async {
                  final ok = await Navigator.push<bool>(
                    context,
                    MaterialPageRoute(
                      builder: (_) => SysReviewPage(
                        sys: sl.sys!,
                        allItems: widget.allItems ?? widget.items,
                      ),
                    ),
                  );
                  if (ok == true && mounted) {
                    changed = true;
                    setState(() {});
                  }
                }
              : (sl.imagePath == null
                    ? null
                    : () => _openSysImage(context, sl.imagePath!)),
          child: Row(
            children: [
              Flexible(
                child: Text(
                  sl.text,
                  style: TextStyle(
                    fontSize: kFsMd,
                    fontWeight: FontWeight.bold,
                    color: _tintFg(context, sl.ok ? kOk : kErr),
                  ),
                ),
              ),
              if (sl.imagePath != null) ...[
                const SizedBox(width: 6),
                Icon(
                  Icons.image_outlined,
                  size: 18,
                  color: _tintFg(context, sl.ok ? kOk : kErr),
                ),
              ],
            ],
          ),
        ),
      if (good && sl == null)
        Text(
          _l(context, '✅ مفيش مشاكل', '✅ No problems'),
          style: TextStyle(color: _tintFg(context, kOk), fontSize: kFsMd),
        ),
    ];
    if (lines.isEmpty) return const SizedBox.shrink();
    final tone = good
        ? kOk
        : (bad.isEmpty && sl != null && !sl.ok ? kErr : kReviewTone);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: _tintBg(context, tone, soft: true),
        border: Border.all(color: _tintBorder(context, tone)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var k = 0; k < lines.length; k++)
            Padding(
              padding: EdgeInsets.only(top: k == 0 ? 0 : 3),
              child: lines[k],
            ),
        ],
      ),
    );
  }

  Widget _reviewValue(String label, String value) => Container(
    padding: const EdgeInsets.all(10),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      borderRadius: BorderRadius.circular(16),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontSize: kFsSm)),
        const SizedBox(height: 8),
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            value,
            style: const TextStyle(fontSize: kFsXl, fontWeight: FontWeight.bold),
          ),
        ),
        const SizedBox(height: 4),
        const SizedBox.shrink(),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    return _buildReview(context);
  }

  Widget _buildReview(BuildContext context) {
    AppSettings.of(context);
    final it = item;
    void openZoom() => Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ReceiptZoomPage(
          path: (!showOrig && (_cropPages[it.path]?.length ?? 0) == 1)
              ? _cropPages[it.path]!.first
              : it.path,
          title: it.orderNum != null
              ? machineLabel(it.orderNum, it.unitName)
              : (it.unitName ?? '؟'),
        ),
      ),
    );
    final image = Container(
      key: const ValueKey('pos2-review-image'),
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      child: ValueListenableBuilder<bool>(
        valueListenable: _zoomed,
        builder: (c, z, _) => PageView.builder(
          controller: _pc,
          physics: z || _manualBusy
              ? const NeverScrollableScrollPhysics()
              : const PageScrollPhysics(),
          itemCount: widget.items.length,
          onPageChanged: (i) {
            _zoomed.value = false;
            setState(() {
              _stash();
              idx = i;
              load();
            });
          },
          itemBuilder: (c, i) => ZoomableImage(
            key: ValueKey(
              '${widget.items[i].path}#${i == idx ? rev : 0}#${showOrig ? 'o' : 'c'}',
            ),
            path: widget.items[i].path,
            paths: showOrig ? null : _cropPages[widget.items[i].path],
            onZoom: (zz) {
              if (i == idx) _zoomed.value = zz;
            },
            // v116: الضغط على الصورة بيفتح التكبير (بدل زرار «تكبير الصورة»)
            onTap: i == idx && !_manualBusy ? openZoom : null,
          ),
        ),
      ),
    );
    final chosen = pdfImageSelection(it.path);
    final choiceNote = _pdfChoiceNotes[it.path];
    final srcOpen = _pdfSrcOpenG || choiceNote != null || _manualBusy;
    // v116: «مصدر الـ PDF» بقى سطر واحد: chip المصدر + ⓘ + معاينة PDF + سهم يفتح «المستلمة | متسكنرة»
    final cs0 = Theme.of(context).colorScheme;
    final scanned = chosen.manual && choiceNote == null;
    Widget seg(String label, bool on, VoidCallback? tap, {Widget? extra}) =>
        Expanded(
          child: Material(
            color: on ? cs0.primary.withAlpha(46) : Colors.transparent,
            child: InkWell(
              onTap: tap,
              child: SizedBox(
                height: 36,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (on) ...[
                      Icon(Icons.check, size: 16, color: cs0.primary),
                      const SizedBox(width: 4),
                    ],
                    Flexible(
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: kFsSm,
                          fontWeight: on ? FontWeight.w700 : FontWeight.w500,
                          color: _manualBusy
                              ? Theme.of(context).disabledColor
                              : (on ? cs0.primary : cs0.onSurface),
                        ),
                      ),
                    ),
                    ?extra,
                  ],
                ),
              ),
            ),
          ),
        );
    final imageTools = Container(
      key: const ValueKey('pos2-image-tools'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(10, 2, 4, 2),
      decoration: BoxDecoration(
        border: Border.all(color: Theme.of(context).colorScheme.outline),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Flexible(
                child: Text(
                  choiceNote != null
                      ? 'الـ PDF مستني اختيار الصورة'
                      : 'مصدر الـ PDF:',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: kFsSm,
                  ),
                ),
              ),
              if (choiceNote == null) ...[
                const SizedBox(width: 6),
                _statusPill(
                  context,
                  scanned ? 'متسكنرة ✓' : 'المستلمة',
                  scanned ? kOk : Colors.blueGrey,
                ),
              ],
              const Spacer(),
              IconButton(
                tooltip: 'ملاحظة',
                visualDensity: VisualDensity.compact,
                iconSize: 18,
                icon: const Icon(Icons.info_outline),
                onPressed: () => ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text(
                      'المراجعة والـ PDF مش بيشغّلوا السكنر لوحدهم. استخدم «متسكنرة» علشان تسكنر بإيدك.',
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: 'معاينة PDF',
                visualDensity: VisualDensity.compact,
                iconSize: 20,
                icon: Icon(
                  Icons.picture_as_pdf_outlined,
                  color: showOrig ? null : cs0.primary,
                ),
                onPressed: _manualBusy
                    ? null
                    : () => setState(() => showOrig = false),
              ),
              IconButton(
                tooltip: srcOpen ? 'اقفل' : 'افتح',
                visualDensity: VisualDensity.compact,
                icon: Icon(srcOpen ? Icons.expand_less : Icons.expand_more),
                onPressed: () => setState(() => _pdfSrcOpenG = !_pdfSrcOpenG),
              ),
            ],
          ),
          if (srcOpen) ...[
            if (choiceNote != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 6, left: 6),
                child: Text(
                  choiceNote,
                  style: TextStyle(color: cs0.error, fontSize: kFsSm),
                ),
              ),
            if (choiceNote != null &&
                recoverableManualPages(it.path).isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 6, left: 6),
                child: OutlinedButton.icon(
                  onPressed: _manualBusy ? null : _restoreSavedManual,
                  icon: const Icon(Icons.restore),
                  label: const Text('استرجاع السكنر المحفوظ'),
                ),
              ),
            if (_manualBusy) ...[
              const LinearProgressIndicator(),
              const Text(
                'جاري حفظ نتيجة السكنر اليدوي...',
                style: TextStyle(fontSize: kFsSm),
              ),
              const SizedBox(height: 4),
            ],
            Padding(
              padding: const EdgeInsets.only(bottom: 6, left: 6),
              child: Container(
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  border: Border.all(color: cs0.outline),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: Row(
                  children: [
                    // نفس «الصورة المستلمة» القديم
                    seg(
                      'المستلمة',
                      !scanned,
                      _manualBusy ? null : _useOriginal,
                    ),
                    Container(width: 1, height: 36, color: cs0.outline),
                    // نفس «سكنر يدوي» القديم؛ لو متسكنرة بالفعل: ↻ يسكنر تاني
                    seg(
                      'متسكنرة',
                      scanned,
                      _manualBusy || scanned ? null : cropBatch,
                      extra: scanned
                          ? InkWell(
                              onTap: _manualBusy ? null : cropBatch,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                ),
                                child: Icon(
                                  Icons.refresh,
                                  size: 18,
                                  color: cs0.primary,
                                ),
                              ),
                            )
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );

    final form = SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          imageTools,
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainer,
              border: Border.all(color: Theme.of(context).colorScheme.outline),
              borderRadius: BorderRadius.circular(14),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  flex: 4,
                  child: TextField(
                    controller: amt,
                    keyboardType: const TextInputType.numberWithOptions(
                      decimal: true,
                    ),
                    decoration: InputDecoration(
                      labelText: tr('المبلغ الإجمالي'),
                      isDense: true,
                      border: InputBorder.none,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Container(
                  width: 1,
                  height: 48,
                  color: Theme.of(context).colorScheme.outlineVariant,
                ),
                const SizedBox(width: 8),
                Expanded(
                  flex: 5,
                  child: DropdownButtonFormField<int>(
                    value: order,
                    isExpanded: true,
                    decoration: const InputDecoration(
                      labelText: 'الماكينة',
                      isDense: true,
                      border: InputBorder.none,
                    ),
                    hint: const Text('اختار الماكينة'),
                    selectedItemBuilder: (c) => [
                      for (var i = 1; i <= machineCount; i++)
                        Align(
                          alignment: AlignmentDirectional.centerStart,
                          child: Text(
                            'ماكينة $i · ${rowNames[terminals[numToTid[i]]!.excelRow]}',
                          ),
                        ),
                    ],
                    items: [
                      for (var i = 1; i <= machineCount; i++)
                        DropdownMenuItem(
                          value: i,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'ماكينة $i - ${rowNames[terminals[numToTid[i]]!.excelRow]}${terminals[numToTid[i]]!.spare ? ' (احتياطي)' : ''}',
                              ),
                              Text(
                                'TID: ${numToTid[i]}  •  MID: ${merchantIdOfRow(terminals[numToTid[i]]!.excelRow) ?? '—'}',
                                style: TextStyle(
                                  fontSize: kFsXs,
                                  color: Theme.of(context)
                                      .colorScheme
                                      .onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                    onChanged: (v) => setState(() => order = v),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 6),
          // v116: قراءة الباتش والسيستم في سطر واحد
          Row(
            children: [
              Expanded(
                child: Text(
                  'قراءة الباتش: ${it.amount > 0 ? it.amount.toStringAsFixed(2) : 'غير مقروء'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: kFsSm),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'السيستم: ${widget.sysLineOf?.call(it)?.sys?.amount?.toStringAsFixed(2) ?? 'محتاج مراجعة'}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: const TextStyle(fontSize: kFsSm),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          _problemsBox(it),
          if (cropNeedsReview(it.path))
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                'اختيار قديم محتاج مراجعة. اختار الصورة المستلمة أو احفظ سكنر يدوي قبل تجهيز الـ PDF.',
                style: TextStyle(color: _tintFg(context, kReviewTone)),
              ),
            ),
          if (cropOf(it.path) != null ||
              mergeOf(it.path).isNotEmpty ||
              mergedInto(it.path) != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                [
                  if (pdfImageSelection(it.path).manual &&
                      !pdfImageSelection(it.path).needsChoice)
                    '✂️ نتيجة سكنر يدوي محفوظة للـ PDF',
                  if (mergeOf(it.path).isNotEmpty)
                    '➕ فيه ${mergeOf(it.path).length} باتش مضموم جنبه في نفس صفحة الـ PDF',
                  if (mergedInto(it.path) != null) '➕ الباتش ده مضموم لصفحة صورة تانية في الـ PDF (مش بيطلع صفحة لوحده)',
                ].join('\n'),
                style: TextStyle(
                  color: _tintFg(context, kInfo),
                  fontSize: kFsMd,
                ),
              ),
            ),
          if (it.dupSuspect || it.userExcluded)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: _tintBg(context, kReviewTone, soft: true),
                border: Border.all(color: _tintBorder(context, kReviewTone)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    it.userExcluded
                        ? '🚫 الإيصال ده مستبعد (مكرر).'
                        : '⚠️ مشكوك إنه مكرر: نفس الماكينة ${it.orderNum ?? ''} ونفس المبلغ. '
                              'مش محسوب في الإجمالي لحد ما تقرر. زوّم على الباتش وقارن.',
                    style: TextStyle(
                      color: _tintFg(context, kReviewTone),
                      fontSize: kFsMd,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton(
                          onPressed: () => resolveDup(true),
                          child: const Text(
                            'مش مكرر - احتسبه باتش إضافي',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: kFsSm),
                          ),
                        ),
                      ),
                      if (!it.userExcluded) ...[
                        const SizedBox(width: 6),
                        Expanded(
                          child: OutlinedButton(
                            onPressed: () => resolveDup(false),
                            child: const Text(
                              'مكرر - استبعده',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontSize: kFsSm),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          if (it.ignoredDoc)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: _tintBg(context, kReviewTone, soft: true),
                border: Border.all(color: _tintBorder(context, kReviewTone)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '📄 التطبيق اتجاهل الصورة دي لأن شكلها إيصال دفع أو مستند مش باتش. '
                    'زوّم وشوف: لو باتش حقيقي ادخله وكمّل المبلغ والماكينة.',
                    style: TextStyle(
                      color: _tintFg(context, kReviewTone),
                      fontSize: kFsMd,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton(
                          onPressed: () => resolveIgnored(true),
                          child: const Text(
                            'ده باتش - ادخله',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: kFsSm),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => resolveIgnored(false),
                          child: const Text(
                            'مش باتش - تجاهله',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: kFsSm),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          if (it.dateOdd)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: _tintBg(context, kReviewTone, soft: true),
                border: Border.all(color: _tintBorder(context, kReviewTone)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '📅 تاريخ الإيصال ${it.date} بينما أغلب الإيصالات ${it.dateMain}.',
                    style: TextStyle(
                      color: _tintFg(context, kReviewTone),
                      fontSize: kFsMd,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton(
                          onPressed: () => resolveDate(true),
                          child: Text(
                            'خليه بتاريخ ${it.dateMain}',
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: kFsSm),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: OutlinedButton(
                          onPressed: () => resolveDate(false),
                          child: const Text(
                            'التاريخ صح - سيبه',
                            textAlign: TextAlign.center,
                            style: TextStyle(fontSize: kFsSm),
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          if (it.weakId &&
              !it.ignoredDoc &&
              !it.dupSuspect &&
              !it.userExcluded &&
              it.row != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                it.how == 'auto-number' || it.how == 'conflict'
                    ? '❓ رقم الماكينة اتحدد تلقائياً (${it.orderNum}) - اتأكد منه واضغط حفظ.'
                    : '❓ الوحدة اتحددت بالاسم/الميرشانت فقط - اتأكد من الماكينة واضغط حفظ.',
                style: TextStyle(
                  color: _tintFg(context, kReviewTone),
                  fontSize: kFsMd,
                ),
              ),
            ),
          if (it.unusual != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(
                '⚠️ ${it.unusual}  (لو المبلغ صح اضغط حفظ)',
                style: TextStyle(
                  color: _tintFg(context, kReviewTone),
                  fontSize: kFsMd,
                ),
              ),
            ),
          if (it.batches.length > 1)
            Text(
              'مجموع الباتشات: ${it.batches.map((b) => b.toStringAsFixed(2)).join(' + ')}',
            ),
          if (it.multiNote != null)
            Text(
              '🧾 ${it.multiNote}',
              style: TextStyle(color: _tintFg(context, kReviewTone)),
            ),
          if (it.alt != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '⚠️ القراءة التانية: ${it.alt!.toStringAsFixed(2)}',
                      style: TextStyle(color: _tintFg(context, kReviewTone)),
                    ),
                  ),
                  TextButton(
                    onPressed: () =>
                        setState(() => amt.text = it.alt!.toStringAsFixed(2)),
                    child: const Text('استخدمها'),
                  ),
                ],
              ),
            ),
          if (it.cands.where((v) => (v - it.amount).abs() >= 0.005).isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'مبالغ لقيتها في الإيصال (اضغط على الصح):',
                    style: TextStyle(
                      fontSize: kFsSm,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: [
                      for (final v in it.cands.where(
                        (v) => (v - it.amount).abs() >= 0.005,
                      ))
                        ActionChip(
                          label: Text(v.toStringAsFixed(2)),
                          onPressed: () =>
                              setState(() => amt.text = v.toStringAsFixed(2)),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          const SizedBox(height: 8),
          const SizedBox(height: 6),
          OutlinedButton.icon(
            onPressed: _openSystem,
            icon: const Icon(Icons.desktop_windows_outlined, size: 18),
            label: const Text('فتح صورة السيستم وتعديلها'),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (cropMode) {
          _finishCrop(null);
        } else {
          _leave();
        }
      },
      child: Scaffold(
        // v116: الشريط فوق الكيبورد كمان (المحتوى بيتسكرل فوقه وما بيستخباش وراه)
        bottomNavigationBar: cropMode
            ? null
            : SafeArea(
                top: false,
                child: Padding(
                  padding: EdgeInsets.fromLTRB(
                    12,
                    8,
                    12,
                    10 + MediaQuery.viewInsetsOf(context).bottom,
                  ),
                  child: Row(
                    children: [
                      OutlinedButton.icon(
                        onPressed: _manualBusy ? null : rotate,
                        icon: const Icon(Icons.rotate_right),
                        label: const Text('تدوير'),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton(
                          onPressed: _manualBusy ? null : () => save(),
                          child: Text(
                            !widget.single && idx < widget.items.length - 1
                                ? 'حفظ والتالي'
                                : 'حفظ',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
        appBar: AppBar(
          title: Text(
            cropMode
                ? 'قص الباتش'
                : 'مراجعة الباتش ${idx + 1} / ${widget.items.length}',
            style: const TextStyle(fontSize: kFsLg, fontWeight: FontWeight.bold),
          ),
          leading: IconButton(
            icon: const Icon(Icons.arrow_back),
            onPressed: () => cropMode ? _finishCrop(null) : _leave(),
          ),
          actions: cropMode
              ? [
                  TextButton(
                    onPressed: () => _finishCrop(
                      const CropResult(null, <String>[], clear: true),
                    ),
                    child: const Text('مسح القص اليدوي'),
                  ),
                ]
              : [
                  IconButton(
                    icon: const Icon(Icons.navigate_before),
                    tooltip: tr('السابق'),
                    onPressed: !_manualBusy && idx > 0
                        ? () => go(idx - 1)
                        : null,
                  ),
                  IconButton(
                    icon: const Icon(Icons.navigate_next),
                    tooltip: tr('التالي'),
                    onPressed: !_manualBusy && idx < widget.items.length - 1
                        ? () => go(idx + 1)
                        : null,
                  ),
                  if (widget.onAsSystem != null)
                    PopupMenuButton<String>(
                      enabled: !_manualBusy,
                      onSelected: (v) {
                        if (v == 'asSys') {
                          final it0 = item;
                          Navigator.pop(context, changed);
                          widget.onAsSystem!(it0);
                        }
                      },
                      itemBuilder: (_) => const [
                        PopupMenuItem(
                          value: 'asSys',
                          child: Text('دي صورة سيستم'),
                        ),
                      ],
                    ),
                ],
        ),
        body: SafeArea(
          child: cropMode
              ? CropEditor(
                  key: ValueKey('crop${it.path}'),
                  path: it.path,
                  cands: cropCands,
                  inline: true,
                  onDone: _finishCrop,
                )
              : Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
                      child: Row(
                        children: [
                          Text(
                            '١ الصورة والقص',
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.primary,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const Spacer(),
                          const Text(
                            '٢ المبلغ والماكينة',
                            style: TextStyle(fontSize: kFsSm),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, c) {
                          if (c.maxWidth > 600) {
                            return Row(
                              children: [
                                Expanded(flex: 3, child: image),
                                Expanded(flex: 2, child: form),
                              ],
                            );
                          }
                          // v116: الصورة ليها ارتفاع أقصى علشان الخانات والنتيجة تبان في نفس الشاشة
                          final kb = MediaQuery.viewInsetsOf(context).bottom > 0;
                          return Column(
                            children: [
                              SizedBox(
                                height: c.maxHeight * (kb ? 0.22 : 0.42),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    12,
                                    6,
                                    12,
                                    0,
                                  ),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(18),
                                    child: image,
                                  ),
                                ),
                              ),
                              Expanded(child: form),
                            ],
                          );
                        },
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}

// ───────────────────── ملفات الماكينات (PDF لكل ماكينة) ─────────────────────
String? loadPdfDir() => _readCfg()['pdfDir'] as String?;

// فولدرات مستندات واتساب (جنب فولدرات الصور)
List<Directory> findWhatsAppDocDirs() {
  final out = <Directory>[];
  for (final d in findWhatsAppImageDirs()) {
    final p = d.path;
    if (p.endsWith('WhatsApp Images')) {
      final dd = Directory(
        '${p.substring(0, p.length - 'WhatsApp Images'.length)}WhatsApp Documents',
      );
      for (final sub in ['', '/Sent', '/Private']) {
        final x = Directory('${dd.path}$sub');
        if (x.existsSync() && !out.any((o) => o.path == x.path)) out.add(x);
      }
    }
  }
  return out;
}

void savePdfDir(String? f) {
  final m = _readCfg();
  m['pdfDir'] = f;
  _writeCfg(m);
}

// اسم الماكينة للعرض: "أبيس 1" / "برج العرب 2" (من غير كلمة ماكينة). الوحدة اللي فيها ماكينة واحدة بس بتظهر باسمها
String machineLabel(int? orderNum, [String? unitName]) {
  if (orderNum == null) return unitName ?? '؟';
  final tid = numToTid[orderNum];
  final info = tid != null ? terminals[tid] : null;
  if (info == null) return unitName ?? '$orderNum';
  final same =
      terminals.values.where((t) => t.excelRow == info.excelRow).toList()
        ..sort((a, b) => a.orderNum.compareTo(b.orderNum));
  final unit = info.unitName.trim();
  if (same.length <= 1) return unit;
  final k = same.indexWhere((t) => t.orderNum == info.orderNum) + 1;
  return '$unit $k';
}

// الاسم الجديد: "1.أبيس.1.يوم.4.11" (وحدة فيها أكتر من ماكينة) أو "17.مديرية.الأمن.يوم.4.11"
String machineNewName(TerminalInfo info, String day, String month) {
  final same =
      terminals.values.where((t) => t.excelRow == info.excelRow).toList()
        ..sort((a, b) => a.orderNum.compareTo(b.orderNum));
  final unit = info.unitName.trim().replaceAll(RegExp(r'\s+'), '.');
  final k = same.indexWhere((t) => t.orderNum == info.orderNum) + 1;
  return [
    info.orderNum.toString(),
    unit,
    if (same.length > 1) '$k',
    'يوم',
    day,
    month,
  ].join('.');
}

// ───────── عدّ إيصالات الدفع: كل إيصال دفع ليه سطر RRN (12 رقم، بيبدأ بـ 63) ─────────
// بنقرا الصفحة على شرائح رأسية ضيقة (القراءة أدق من الصفحة كلها)، وبنجمع "نقاط ارتكاز"
// (سطر RRN) لكل إيصال. إيصالات الإقفال والملخص ما فيهاش RRN فمبتتعدّش.
final RegExp _dateRe = RegExp(
  r'(20\d{2})[^\d\n]{1,3}(\d{2})[^\d\n]{1,3}(\d{2})',
);

String? _dayKey(String text) {
  for (final m in _dateRe.allMatches(text)) {
    final mo = int.parse(m.group(2)!), d = int.parse(m.group(3)!);
    if (mo >= 1 && mo <= 12 && d >= 1 && d <= 31) return '$d.$mo';
  }
  return null;
}

// null = مفيش RRN في السطر | 12 رقم = RRN كامل | 'P' = RRN مقروء ناقص
String? _anchorOf(String t) {
  final m =
      RegExp(
        r'R{1,2}N\W{0,3}((?:\d\s?){9,12})',
        caseSensitive: false,
      ).firstMatch(t) ??
      RegExp(r'(?<!\d)(63(?:\d\s?){7,10})(?!\d)').firstMatch(t);
  if (m == null) return null;
  final d = m.group(1)!.replaceAll(RegExp(r'\s'), '');
  if (d.length < 9) return null;
  if (d.length == 12 && d.startsWith('63')) return d;
  return 'P';
}

const double _stripScale = 1.5;

// بيقص الصفحة لـ 5 شرائح رأسية (أعمدة) متداخلة ويكبّرها. بيرجّع [عرض، ارتفاع، x0 لكل شريحة...]
List<int> _makeStrips(String src, String prefix) {
  final im = img.decodeImage(File(src).readAsBytesSync());
  if (im == null) return [];
  final w = im.width, h = im.height;
  // التحسين الأقصى للسرعة والدقة: 4 شرائح عريضة بدلاً من 5 أو 6.
  const n = 4;
  final sw = w * 0.40; // 40% من العرض
  final step = (w - sw) / (n - 1); // مسافة التحرك
  final out = <int>[w, h];

  for (var i = 0; i < n; i++) {
    final x0 = (i * step).round();
    final x1 = math.min(w, (x0 + sw).round());
    var c = img.copyCrop(im, x: x0, y: 0, width: x1 - x0, height: h);
    c = img.copyResize(
      c,
      width: (c.width * _stripScale).round(),
      interpolation: img.Interpolation.linear,
    );
    File('${prefix}_$i.jpg').writeAsBytesSync(img.encodeJpg(c, quality: 90));
    out.add(x0);
  }
  return out;
}

class Anchor {
  String? rrn;
  String? day;
  int pg = 0; // رقم الصفحة اللي اتقرا منها (للكشف عن الإيصال المكرر)
  final double l, r, cy;
  Anchor(this.rrn, this.day, this.l, this.r, this.cy);
}

class MCollector {
  final List<List<Anchor>> pages = [];
  int slips = 0; // أوراق تعريف اتجاهلت
  final StringBuffer text = StringBuffer();
  double pageH = 3000;
  int curPage = 0; // رقم صفحة الـ PDF الحالية (بيتحدد في العد السريع بس)
  bool trackDups =
      false; // كشف الإيصال المكرر شغال في العد السريع بس (قراءة واحدة لكل صفحة)

  void add(Anchor n) {
    n.pg = curPage > 0 ? curPage : pages.length;
    final list = pages.last;
    for (final a in list) {
      // نفس الإيصال اتقرا من شريحتين متداخلتين: نفس المكان على الصفحة
      if (a.l < n.r && n.l < a.r && (a.cy - n.cy).abs() < pageH * 0.012) {
        a.rrn ??= n.rrn;
        a.day ??= n.day;
        return;
      }
    }
    list.add(n);
  }

  MScan finish() {
    final r = MScan();
    final seen = <String>{};
    final firstPg = <String, int>{};
    final numPg = <int, int>{};
    final days = <String, int>{};
    final partialDays = <String>[];
    for (final a in pages.expand((p) => p)) {
      if (a.rrn != null) {
        if (!seen.contains(a.rrn!)) {
          firstPg[a.rrn!] = a.pg;
        } else if (trackDups) {
          // نفس رقم الإيصال (RRN) ظهر تاني: للمعرفة بس، مش بيتخصم من العدد
          r.dups
              .putIfAbsent(a.rrn!, () => <int>[firstPg[a.rrn!] ?? 0])
              .add(a.pg);
        }
        if (!seen.contains(a.rrn!)) {
          final nn = a.rrn!.length > 6
              ? int.tryParse(a.rrn!.substring(6))
              : null;
          if (nn != null) numPg[nn] = a.pg;
        }
        if (seen.add(a.rrn!)) {
          r.full++;
          r.rrnDay[a.rrn!] = a.day;
          if (a.day != null) days[a.day!] = (days[a.day!] ?? 0) + 1;
        }
      } else {
        r.partial++;
        if (a.day != null) {
          partialDays.add(a.day!);
          days[a.day!] = (days[a.day!] ?? 0) + 1;
        }
      }
    }
    final all = text.toString();
    r.nonPayment = RegExp(
      r'GRAND\s*TOTAL|TOTAL\s*NET\s*AMOUNT|BATCH\s*CLOS|SUMMARY|REPRINT|DUPLICATE|SUCCESSF',
      caseSensitive: false,
    ).hasMatch(all);

    // الماكينة: أكتر Terminal ID متكرر
    final tc = <String, int>{};
    for (final m in RegExp(r'(?<!\d)(\d{8})(?!\d)').allMatches(all)) {
      var c = m.group(1)!;
      c = tidFix[c] ?? c;
      if (terminals.containsKey(c)) tc[c] = (tc[c] ?? 0) + 1;
    }
    r.tid = tc.isNotEmpty
        ? tc.entries.reduce((a, b) => a.value >= b.value ? a : b).key
        : (findTerminalIn([all]) ?? discoverTerminal([all]));

    // اليوم الأغلب + الإيصالات اللي مش تبع نفس اليوم
    if (days.isEmpty) {
      for (final m in _dateRe.allMatches(all)) {
        final k = _dayKey(m.group(0)!);
        if (k != null) days[k] = (days[k] ?? 0) + 1;
      }
    }
    if (days.isNotEmpty) {
      final best = days.entries
          .reduce((a, b) => a.value >= b.value ? a : b)
          .key;
      final p = best.split('.');
      r.day = p[0];
      r.month = p[1];
      r.rrnDay.forEach((rrn, d) {
        if (d != null && d != best)
          r.otherDay.add('إيصال ${rrn.substring(6)} بتاريخ $d');
      });
      for (final d in partialDays) {
        if (d != best) r.otherDay.add('إيصال (رقمه مش واضح) بتاريخ $d');
      }
    }

    // تسلسل أرقام الإيصالات (آخر 6 أرقام من الـ RRN): أكبر مجموعة متتالية
    final nums = r.rrnDay.keys.map((k) => int.parse(k.substring(6))).toList()
      ..sort();
    if (nums.length >= 2) {
      var bestStart = 0, bestLen = 1, start = 0;
      for (var i = 1; i <= nums.length; i++) {
        if (i == nums.length || nums[i] - nums[i - 1] > 15) {
          if (i - start > bestLen) {
            bestLen = i - start;
            bestStart = start;
          }
          start = i;
        }
      }
      final cl = nums.sublist(bestStart, bestStart + bestLen);
      r.seqMin = cl.first;
      r.seqMax = cl.last;
      final have = cl.toSet();
      for (var n = cl.first; n <= cl.last; n++) {
        if (!have.contains(n)) {
          r.seqMissing.add(n);
          // الصفحة = صفحة أقرب رقم أصغر موجود (الإيصالات متتالية بترتيب الصفحات)
          var prev = n - 1;
          while (prev >= cl.first && !have.contains(prev)) {
            prev--;
          }
          final pg = numPg[prev];
          if (pg != null && pg > 0)
            r.seqMissingByPage.putIfAbsent(pg, () => <int>[]).add(n);
        }
      }
    }
    return r;
  }
}

class MScan {
  int full = 0, partial = 0;
  final Map<String, List<int>> dups =
      {}; // RRN -> الصفحات اللي ظهر فيها (أول مرة + التكرارات)
  final Map<int, List<int>> seqMissingByPage =
      {}; // رقم الصفحة -> أرقام إيصالات ناقصة غالباً في الصفحة دي
  final Map<String, String?> rrnDay = {};
  bool nonPayment = false;
  String? tid, day, month;
  final List<String> otherDay = [];
  int? seqMin, seqMax;
  final List<int> seqMissing = [];

  int get count => full + partial;
  int? get rangeLen => seqMin == null ? null : seqMax! - seqMin! + 1;
  bool get agree => rangeLen == null || count == rangeLen;
  String get rangeText => seqMin == null
      ? ''
      : ' • التسلسل ${seqMin.toString().padLeft(6, '0')}-${seqMax.toString().padLeft(6, '0')} ($rangeLen)';
  String get seqNote {
    final miss = seqMissing
        .take(10)
        .map((n) => n.toString().padLeft(6, '0'))
        .join(' - ');
    return 'العدد $count بس التسلسل $rangeLen'
        '${seqMissing.isNotEmpty ? '\nأرقام مش لاقيها: [ $miss ]${seqMissing.length > 10 ? ' ...' : ''}' : ''}'
        '\n(ممكن إيصالات ناقصة أو مش اتقرت، راجع الملف)';
  }
}

void _collect(RecognizedText res, double x0, double scale, MCollector col) {
  col.text.writeln(res.text);
  final lines = toLines(res);
  final dates = lines.where((l) => _dayKey(l.text) != null).toList();
  for (final l in lines) {
    final a = _anchorOf(l.text);
    if (a == null) continue;
    var day = _dayKey(l.text);
    if (day == null) {
      OcrLine? best;
      var bd = double.infinity;
      for (final d in dates) {
        final dy = (d.cy - l.cy).abs();
        if (dy > l.h * 5) continue;
        if (!(d.left < l.right + 60 && l.left < d.right + 60)) continue;
        if (dy < bd) {
          bd = dy;
          best = d;
        }
      }
      if (best != null) day = _dayKey(best.text);
    }
    col.add(
      Anchor(
        a == 'P' ? null : a,
        day,
        x0 + l.left / scale,
        x0 + l.right / scale,
        l.cy / scale,
      ),
    );
  }
}

// قراءة الصفحة كلها + قراءة شرائح مكبّرة، وبعدين دمج النتايج (نفس الإيصال بيتعدّ مرة)
int _tmStrips = 0, _tmOcr = 0; // تشخيص: مجموع الوقت (ms) لعمل الشرائح وللـ OCR

Future<void> ocrPageStrips(
  TextRecognizer rec,
  String pngPath,
  String prefix,
  MCollector col,
) async {
  final sw = Stopwatch()..start();
  // تقطيع الشرائح (Dart صرف وبطيء) بيشتغل في isolate بالتوازي مع OCR الصفحة الكاملة
  final stripsF = Isolate.run(() => _makeStrips(pngPath, prefix))
      .then<List<int>>((v) => v, onError: (_) => <int>[]);
  RecognizedText? whole;
  try {
    whole = await _ocr(rec, pngPath);
  } catch (_) {}
  final tWhole = sw.elapsedMilliseconds;
  final info = await stripsF;
  _tmStrips += sw.elapsedMilliseconds - tWhole;
  col.pageH = info.length >= 2 ? info[1].toDouble() : 3000;
  col.pages.add(<Anchor>[]);
  if (whole != null && _isIdSlip(whole)) {
    col.slips++;
    for (var i = 2; i < info.length; i++) {
      try {
        File('${prefix}_${i - 2}.jpg').deleteSync();
      } catch (_) {}
    }
    _tmOcr += tWhole;
    return;
  }
  if (whole != null) _collect(whole, 0, 1, col);
  final t1 = sw.elapsedMilliseconds;
  for (var i = 2; i < info.length; i++) {
    final fp = '${prefix}_${i - 2}.jpg';
    try {
      final res = await _ocr(rec, fp);
      _collect(res, info[i].toDouble(), _stripScale, col);
    } catch (_) {}
    try {
      File(fp).deleteSync();
    } catch (_) {}
  }
  _tmOcr += tWhole + (sw.elapsedMilliseconds - t1);
}

// ───────── حالة فحص إيصالات الدفع: بتتحفظ بعد كل ملف علشان لو التطبيق اتقفل يكمّل من مكانه ─────────
final String mStatePath = '$baseDir/.app_machines.json';
final String defaultMDest = '$baseDir/وحدات';

String loadMOut() => (_readCfg()['mOut'] as String?) ?? defaultMDest;

void saveMOut(String? f) {
  final m = _readCfg();
  m['mOut'] = f;
  _writeCfg(m);
}

// عدد الإيصالات الإلكترونية من صورة السيستم لكل ماكينة (رقم الماكينة -> العدد). مقياس بس
// عدد العمليات الإجمالي من أعلى صورة السيستم (إلكتروني + يدوي + ملغي). null لو العدد متناقض/مش مقروء
// v113: عدد السيستم في تبويب إيصالات الدفع: الإلكتروني، والمكتوب بإيدك بيغلب
// (لو كتبت نفس إجمالي العمليات المقروء يفضل الإلكتروني المقروء).
int? sysPayCountOf(SysTotal s) {
  final mt = s.manualTotal;
  if (mt == null) return s.txn;
  if (s.txn != null && s.txnAll != null && mt == s.txnAll) return s.txn;
  return mt;
}

int? sysCountOf(SysTotal s) =>
    s.manualTotal ?? (s.txn == null ? null : (s.txnAll ?? s.txn));

// سبب المراجعة: سبب الماكينة، أو تناقض أعداد صورة السيستم (الإجمالي مش مطابق للتفاصيل)
String? _sysReviewMsg(SysTotal s) =>
    s.review ??
    ((s.manualTotal == null && s.txnAll != null && s.txn == null)
        ? 'أعداد السيستم متناقضة: راجع إجمالي العمليات'
        : null);

bool _sysNeedsReview(SysTotal s) {
  if (s.tid == null || s.amount == null) return true;
  // أعداد متناقضة = مشكلة رقمية: علامة "راجعته" مبتشيلهاش
  if (s.manualTotal == null && s.txnAll != null && s.txn == null) return true;
  return s.review != null && s.review != s.reviewedMsg;
}

// مبلغ الباتش لكل ترمنل (نفس قواعد batchAmtByNum: أي باتش مش مؤكد للماكينة بيلغي مبلغها)
Map<String, double> batchAmtByTidOf(List<ReceiptItem> items) {
  final byNum = <int, double>{};
  final bad = <int>{};
  for (final it in items) {
    if (!it.counts) continue;
    final n =
        it.orderNum ?? (it.tid != null ? terminals[it.tid]?.orderNum : null);
    if (n == null) continue;
    if (!it.ok || it.amount <= 0) {
      bad.add(n);
      continue;
    }
    byNum[n] = (byNum[n] ?? 0) + it.amount;
  }
  for (final n in bad) {
    byNum.remove(n);
  }
  final out = <String, double>{};
  for (final e in terminals.entries) {
    final v = byNum[e.value.orderNum];
    if (v != null) out[e.key] = round2(v);
  }
  return out;
}

int _tidDigitDist(String a, String b) {
  if (a.length != b.length) return _editDist(a, b);
  var d = 0;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) d++;
  }
  return d;
}

// ترمنل صورة السيستم ممكن يتقرا غلط في رقم واحد ويطلع ماكينة تانية حقيقية (50335710 أبيس 1 ← 50335711 برج العرب 4).
// الـ OCR لاتيني فمش بيقرا اسم الوحدة العربي، فبنتأكد بالمبلغ: لو مبلغ السيستم مش مطابق لباتش الترمنل المقروء
// ومطابق بالظبط لباتش ماكينة واحدة بس فرقها رقم واحد → دي الماكينة الصح. لو مطابق لأكتر من واحدة (أو مفيش باتش
// للترمنل المقروء وفيه جيران ليهم باتش) → "راجع الماكينة" ومش بنغيّر حاجة. الترمنل اللي اتحدد بإيدك مبيتغيرش.
List<String> reconcileSysTids(
  List<SysTotal> sys,
  Map<String, double> batchByTid,
) {
  final logs = <String>[];
  bool eq(double a, double b) => (a - b).abs() < 0.005;
  // ترمنلات صور سيستم تانية مقروءة/متأكدة (علشان المبلغ مايتربطش بماكينة ليها صورة سيستم بالفعل)
  final claimed = <String>{
    for (final o in sys)
      if (o.tid != null && !o.tidByAmt) o.tid!,
  };
  for (final s in sys) {
    s.review = null;
    if (s.manual) continue;
    // v96: الترمنل اللي اتحدد بالمبلغ في مرة قبل كده بيتحسب من جديد (لو الباتشات اتغيرت)
    if (s.tidByAmt) {
      s.tid = null;
      s.tidByAmt = false;
    }
    final amt = s.amount;
    // شريط A2R SYS: الترمنل من الوحدة المختارة في تطبيق A2R (مش من قراءة الشاشة)
    final st = s.stripTid;
    if (st != null) {
      final paper = s.paperTid ?? tidOfUnitCode(s.unitCode);
      if (paper == null || paper == st || _tidDigitDist(paper, st) <= 1) {
        if (s.tid != st) {
          s.tidFixFrom ??= s.tid;
          s.tid = st;
        }
        logs.add('SYS_STRIP $st (${s.file})');
        continue;
      }
      // الورقة بتقول ماكينة تانية خالص (الموظف مختار وحدة غلط في A2R، أو صوّر سيستم ماكينة تانية)
      final bS = batchByTid[st], bP = batchByTid[paper];
      if (amt != null && bS != null && eq(bS, amt)) {
        s.tid = st;
        logs.add('SYS_STRIP $st (الورقة $paper، المبلغ مطابق للشريط) (${s.file})');
        continue;
      }
      if (amt != null && bP != null && eq(bP, amt)) {
        s.tidFixFrom ??= st;
        s.tid = paper;
        logs.add('SYS_STRIP_MISMATCH شريط $st ≠ ورقة $paper، المبلغ مطابق للورقة (${s.file})');
        continue;
      }
      s.tid = st;
      s.review = 'راجع الماكينة: الشريط بيقول ${_tidName(st)} والورقة بتقول ${_tidName(paper)}';
      logs.add('SYS_STRIP_MISMATCH شريط $st ≠ ورقة $paper (${s.file})');
      continue;
    }
    // v96: الإيصال الجديد فيه كود الوحدة بالإنجليزي → نتأكد إنه نفس ماكينة الترمنل
    final codeTid = tidOfUnitCode(s.unitCode);
    if (codeTid != null) {
      final rt = s.tid;
      if (rt == codeTid) continue; // الكود والترمنل متفقين
      if (rt == null) {
        s.tid = codeTid;
        logs.add('SYS_CODE_TID ${s.unitCode}→$codeTid (${s.file})');
        continue;
      }
      final ownR = amt == null ? null : batchByTid[rt];
      if (ownR != null && eq(ownR, amt!)) {
        // الترمنل المقروء مطابق لباتشه بالظبط: الكود هو اللي اتقرا غلط
        logs.add('SYS_CODE_MISMATCH ${s.unitCode}≠$rt (المبلغ مطابق للترمنل) (${s.file})');
        continue;
      }
      final codeBatch = batchByTid[codeTid];
      final amtOk = codeBatch == null || (amt != null && eq(codeBatch, amt));
      if (_tidDigitDist(rt, codeTid) <= 1 && amtOk) {
        s.tidFixFrom ??= rt;
        s.tid = codeTid;
        logs.add('SYS_CODE_FIX $rt→$codeTid بكود الوحدة ${s.unitCode} (${s.file})');
      } else {
        s.review = 'راجع الماكينة: كود الوحدة ${s.unitCode} مش مطابق للترمنل $rt';
      }
      continue;
    }
    // v96: الترمنل مش مقروء (إيصال v51 مفيهوش ترمنل، أو المؤشر مغطي رقم) → بالمبلغ:
    // باتش متأكد واحد بس بنفس المبلغ بالظبط = هي دي الماكينة، غير كده "راجع الماكينة"
    if (s.tid == null) {
      if (amt == null) continue;
      final hits = [
        for (final e in batchByTid.entries)
          if (!claimed.contains(e.key) && eq(e.value, amt)) e.key,
      ];
      if (hits.length == 1) {
        s.tid = hits.first;
        s.tidByAmt = true;
        logs.add(
          'SYS_TID_BY_AMOUNT ${hits.first} بالمبلغ ${amt.toStringAsFixed(2)} (${s.file})',
        );
      } else if (hits.length > 1) {
        s.review = 'راجع الماكينة: الترمنل مش مقروء والمبلغ مطابق لأكتر من ماكينة';
      } else {
        s.review = 'راجع الماكينة: الترمنل مش مقروء ومفيش باتش بنفس المبلغ';
      }
      continue;
    }
    final tid = s.tid;
    if (tid == null || amt == null || !terminals.containsKey(tid)) continue;
    final own = batchByTid[tid];
    if (own != null && eq(own, amt)) continue;
    final nbrs = [
      for (final k in terminals.keys)
        if (k != tid && _tidDigitDist(k, tid) <= 1) k,
    ];
    if (nbrs.isEmpty) continue;
    final hits = [
      for (final k in nbrs)
        if (batchByTid[k] != null && eq(batchByTid[k]!, amt)) k,
    ];
    if (hits.length == 1) {
      s.tidFixFrom ??= tid;
      s.tid = hits.first;
      logs.add(
        'SYS_TID_FIX $tid→${hits.first} بالمبلغ ${amt.toStringAsFixed(2)} (${s.file})',
      );
    } else if (hits.length > 1) {
      s.review = 'راجع الماكينة: المبلغ مطابق لأكتر من ماكينة';
    } else {
      // مفيش تطابق بالظبط: لو باتش ماكينة جارة (فرق رقم واحد) قريب من المبلغ وأقرب بكتير من باتش الترمنل
      // المقروء → غالباً الترمنل اتقرا غلط وفيه فرق حقيقي صغير (50383702 مصطفى كامل اتقرا 50383700 خدمات مصر
      // وفرق 0.73). تنبيه بس، مش بنغيّر الماكينة.
      final tol = math.max(5.0, amt * 0.01);
      final ownDiff = own == null ? null : (own - amt).abs();
      String? near;
      double? nearDiff;
      for (final k in nbrs) {
        final b = batchByTid[k];
        if (b == null) continue;
        final d = (b - amt).abs();
        if (d > tol) continue;
        if (ownDiff != null && d >= ownDiff / 2) continue;
        if (nearDiff == null || d < nearDiff) {
          near = k;
          nearDiff = d;
        }
      }
      if (near != null) {
        s.review = 'راجع الماكينة: ممكن تكون ${_tidName(near)} — مبلغ السيستم قريب من الباتش بتاعها';
        logs.add(
          'SYS_TID_NEAR $tid؟→$near فرق ${nearDiff!.toStringAsFixed(2)} (${s.file})',
        );
      } else if (own == null && nbrs.any(batchByTid.containsKey)) {
        s.review = 'راجع الماكينة: مفيش باتش للترمنل $tid';
      }
    }
  }
  return logs;
}

final Set<String> _sysFixLogged = <String>{};
void _logSysFixes(List<String> logs) {
  for (final l in logs) {
    if (!_sysFixLogged.add(l)) continue;
    try {
      File('$outputDir/ocr_debug.txt')
        ..createSync(recursive: true)
        ..writeAsStringSync('$l\n', mode: FileMode.append);
    } catch (_) {}
  }
}

Map<int, int> sysTxnByNum = <int, int>{};
Map<int, int> batchTxnByNum =
    <int, int>{}; // رقم الماكينة -> عدد الباتش فقط (من غير السيستم)
Map<int, double> batchAmtByNum =
    <
      int,
      double
    >{}; // رقم الماكينة -> إجمالي مبلغ الباتش (من إيصال الإقفال، لو مؤكد)
Map<int, double> sysAmtByNum =
    <int, double>{}; // رقم الماكينة -> إجمالي مبلغ السيستم
Map<int, int> machCountByNum =
    <int, int>{}; // رقم الماكينة -> عدد إيصالات الدفع

// لو عدد الـ PDF = عدد السيستم (إلكترونية): ملاحظة التسلسل (RRN) متتحسبش مراجعة. ده القرار الوحيد اللي السيستم بيحسمه
bool _sysCntMatch(MResult r) {
  final n = r.orderNum;
  if (n == null || r.count < 0) return false;
  return sysTxnByNum[n] == r.count;
}

// الفرق (في عدد الإيصالات) الأقل من الرقم ده = تحذير بس، مش مراجعة. لملفات إيصالات الدفع فقط
const int kSoftGap = 6;

class MResult {
  final String pdfName;
  String srcPath = '';
  int size = 0;
  String? openPath;
  int? orderNum;
  String? newName;
  int count = -1; // -1 = لسه ما اتعدّش
  int tries = 0;
  String detail = '';
  final List<String> idNotes = [];
  final List<String> cntNotes = [];
  List<String> altTids = []; // مرشحين تانيين للماكينة (مش بيتحفظوا)
  Map<String, double> votes = {};
  Map<int, int> pageCounts =
      {}; // رقم الصفحة -> عدد الإيصالات فيها (من العد السريع)
  Set<int> pageWarn = {}; // صفحات طرق العد اختلفت فيها
  Map<int, String> pageNote =
      {}; // رقم الصفحة -> شرح (اتصحّحت / رقم ناقص / تعارض)
  double amtSum = 0; // مجموع المبالغ المقروءة من الإيصالات
  int amtRead = 0; // عدد الإيصالات اللي مبلغها اتقرا بوضوح
  String? tidUsed, dayUsed, monthUsed;
  bool idOk = true;
  bool cntOk = true;
  int verdict =
      0; // 0 = لسه ما اتراجعش، 1 = صح (يفضل مع ملفات اليوم)، -1 = غلط (مستبعد)
  final TextEditingController ctl = TextEditingController();
  MResult(this.pdfName);

  bool get excluded => verdict < 0;
  bool get pending => count < 0 && !excluded;
  bool seqBad =
      false; // العدد مختلف عن تسلسل الـ RRN بـ kSoftGap إيصالات أو أكتر
  bool get ok =>
      verdict != 0 || (idOk && cntOk && (!seqBad || _sysCntMatch(this)));
  // فرق بسيط (أقل من kSoftGap إيصالات، ناقص أو زيادة): الملف سليم ومش بيدخل المراجعة، بس عليه علامة تحذير ⚠️
  bool get softWarn {
    if (excluded || pending || verdict != 0 || !ok) return false;
    final sl = _seqLenReliable(this);
    final g = sl == null ? null : count - sl;
    final d = _batchDiff(this);
    return (g != null && g != 0 && g.abs() < kSoftGap) ||
        (d != null && d != 0 && d.abs() < kSoftGap);
  }

  String get key => '$pdfName:$size';
  List<String> get notes => [...idNotes, ...cntNotes];

  Map<String, dynamic> toJson() => {
    'pdfName': pdfName,
    'srcPath': srcPath,
    'size': size,
    'openPath': openPath,
    'orderNum': orderNum,
    'tidUsed': tidUsed,
    'newName': newName,
    'count': count,
    'tries': tries,
    'detail': detail,
    'idNotes': idNotes,
    'cntNotes': cntNotes,
    'idOk': idOk,
    'cntOk': cntOk,
    'seqBad': seqBad,
    'verdict': verdict,
    'exp': ctl.text,
    'pageCounts': pageCounts.map((k, v) => MapEntry('$k', v)),
    'pageWarn': pageWarn.toList(),
    'pageNote': pageNote.map((k, v) => MapEntry('$k', v)),
    'amtSum': amtSum,
    'amtRead': amtRead,
  };

  static MResult fromJson(Map<String, dynamic> j) {
    final r = MResult((j['pdfName'] ?? '').toString());
    r.srcPath = (j['srcPath'] ?? '').toString();
    r.size = (j['size'] as num?)?.toInt() ?? 0;
    r.openPath = j['openPath'] as String?;
    r.orderNum = (j['orderNum'] as num?)?.toInt();
    r.tidUsed = j['tidUsed'] as String?;
    r.newName = j['newName'] as String?;
    r.count = (j['count'] as num?)?.toInt() ?? -1;
    r.tries = (j['tries'] as num?)?.toInt() ?? 0;
    r.detail = (j['detail'] ?? '').toString();
    r.idNotes.addAll(
      ((j['idNotes'] as List?) ?? const []).map((e) => e.toString()),
    );
    r.cntNotes.addAll(
      ((j['cntNotes'] as List?) ?? const []).map((e) => e.toString()),
    );
    r.idOk = j['idOk'] != false;
    r.cntOk = j['cntOk'] != false;
    r.seqBad = j['seqBad'] == true;
    r.verdict = (j['verdict'] as num?)?.toInt() ?? 0;
    r.ctl.text = (j['exp'] ?? '').toString();
    final pc = j['pageCounts'];
    if (pc is Map) {
      pc.forEach((k, v) {
        final kk = int.tryParse('$k');
        final vv = (v as num?)?.toInt();
        if (kk != null && vv != null) r.pageCounts[kk] = vv;
      });
    }
    final pw = j['pageWarn'];
    if (pw is List) r.pageWarn.addAll(pw.map((e) => (e as num).toInt()));
    final pn = j['pageNote'];
    if (pn is Map) {
      pn.forEach((k, v) {
        final kk = int.tryParse('$k');
        if (kk != null) r.pageNote[kk] = '$v';
      });
    }
    r.amtSum = ((j['amtSum'] as num?) ?? 0).toDouble();
    r.amtRead = (j['amtRead'] as num?)?.toInt() ?? 0;
    return r;
  }
}

List<MResult> loadMState() {
  try {
    final l = readJsonSafe(mStatePath);
    if (l is! List) return [];
    return l
        .whereType<Map>()
        .map((e) => MResult.fromJson(Map<String, dynamic>.from(e)))
        .toList();
  } catch (_) {
    return [];
  }
}

void saveMState(List<MResult> rs) {
  try {
    writeJsonSafe(mStatePath, rs.map((r) => r.toJson()).toList());
  } catch (_) {}
}

// v105: ملف دفع قديم اتنزّل بالغلط — كل التواريخ المقروءة فيه (الورقة اللي عليها التاريخ + الإيصالات)
// أقدم من أول يوم في الفترة، ومفيش ولا تاريخ واحد من الفترة. من نفس النص اللي اتقرا للتعريف (مفيش قراءة زيادة).
// بيرجّع التاريخ الأغلب (يوم.شهر) لو الملف قديم، و null لو لأ أو مش متأكد (أقل من تاريخين).
final RegExp _dmyRe = RegExp(r'(?<!\d)(\d{1,2})[./\-](\d{1,2})[./\-](20\d{2})(?!\d)');
String? oldPdfDay(String text, DateTime cutoff, DateTime now) {
  final today = DateTime(now.year, now.month, now.day);
  final cnt = <String, int>{};
  var old = 0;
  void add(int y, int mo, int d) {
    if (mo < 1 || mo > 12 || d < 1 || d > 31) return;
    final dt = DateTime(y, mo, d);
    if (dt.month != mo) return; // تاريخ مش موجود (31.11)
    if (dt.isAfter(today.add(const Duration(days: 1)))) return; // مستقبل = قراءة غلط
    if (!dt.isBefore(cutoff)) {
      old = -100000; // فيه تاريخ من الفترة: مش قديم
      return;
    }
    old++;
    final k = '$d.$mo';
    cnt[k] = (cnt[k] ?? 0) + 1;
  }
  for (final m in _dateRe.allMatches(text)) {
    add(int.parse(m.group(1)!), int.parse(m.group(2)!), int.parse(m.group(3)!));
  }
  for (final m in _dmyRe.allMatches(text)) {
    add(int.parse(m.group(3)!), int.parse(m.group(2)!), int.parse(m.group(1)!));
  }
  if (old < 2 || cnt.isEmpty) return null;
  return cnt.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
}

// تعريف سريع: الماكينة (Terminal ID) + اليوم من نص صفحة أو أكتر
class MIdent {
  String? tid, day, month;
}

MIdent _identify(String all) {
  final r = MIdent();
  final tc = <String, int>{};
  for (final m in RegExp(r'(?<!\d)(\d{8})(?!\d)').allMatches(all)) {
    var c = m.group(1)!;
    c = tidFix[c] ?? c;
    if (terminals.containsKey(c)) tc[c] = (tc[c] ?? 0) + 1;
  }
  r.tid = tc.isNotEmpty
      ? tc.entries.reduce((a, b) => a.value >= b.value ? a : b).key
      : (findTerminalIn([all]) ?? discoverTerminal([all]));
  final days = <String, int>{};
  for (final m in _dateRe.allMatches(all)) {
    final k = _dayKey(m.group(0)!);
    if (k != null) days[k] = (days[k] ?? 0) + 1;
  }
  if (days.isNotEmpty) {
    final best = days.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
    final p = best.split('.');
    r.day = p[0];
    r.month = p[1];
  }
  return r;
}

// ───────── تعريف الماكينة من جوه الـ PDF بس (تصويت بين الصفحات) — مفيش اعتماد على اسم الملف ─────────
// أصوات صفحة واحدة: "TERMINAL ID" بوزن 3، أي رقم 8 خانات معروف بوزن 1، وتقريبي (غلطة رقم) بوزن 0.5
Map<String, double> _tidVotes(String text) {
  final v = <String, double>{};
  final lab = _tidLabeled(text);
  if (lab != null) v[lab] = (v[lab] ?? 0) + 3;
  for (final m in RegExp(r'(?<!\d)(\d{8})(?!\d)').allMatches(text)) {
    final c0 = m.group(1)!;
    final c = tidFix[c0] ?? c0;
    if (terminals.containsKey(c)) v[c] = (v[c] ?? 0) + 1;
  }
  if (v.isEmpty) {
    final f = findTerminalFuzzyIn([text], null);
    if (f != null) v[f] = 0.5;
  }
  return v;
}

List<MapEntry<String, double>> _rankVotes(Map<String, double> votes) {
  final l = votes.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  return l;
}

int _cmpM(MResult a, MResult b) {
  final c = (a.orderNum ?? 99).compareTo(b.orderNum ?? 99);
  return c != 0
      ? c
      : (a.newName ?? a.pdfName).compareTo(b.newName ?? b.pdfName);
}

// ───────────────────── تقرير إيصالات الدفع ─────────────────────
String _l(BuildContext c, String ar, String en) =>
    AppSettings.of(c).isAr ? ar : en;

class _NoteKind {
  final String key;
  final int sev; // 2 = لازم تراجع، 1 = انتبه، 0 = معلومة
  final IconData icon;
  final String titleAr, titleEn, whyAr, whyEn, fixAr, fixEn;
  const _NoteKind(
    this.key,
    this.sev,
    this.icon,
    this.titleAr,
    this.titleEn,
    this.whyAr,
    this.whyEn,
    this.fixAr,
    this.fixEn,
  );
}

const List<_NoteKind> _kNoteKinds = [
  _NoteKind(
    'seq',
    2,
    Icons.format_list_numbered,
    'العدد مش مطابق لتسلسل الإيصالات',
    'Count does not match the receipt sequence',
    'أرقام الإيصالات (RRN) متتالية، فالعدد المتوقع هو من أول رقم لآخر رقم. العدد اللي اتعدّ مختلف عنه، يعني غالباً فيه إيصال ناقص في الملف أو التطبيق ما قراش إيصال.',
    'Receipt numbers (RRN) are consecutive, so the expected count is first-to-last number. The counted number differs, so a receipt is probably missing from the file or was not read.',
    'افتح الملف وراجع الأرقام اللي مش لاقيها (مكتوبة تحت)، وسجّل العدد الصح في خانة "الصح" لو اتأكدت.',
    'Open the file and check the missing numbers listed below, then enter the right count in the "Correct" field if you are sure.',
  ),
  _NoteKind(
    'otherday',
    2,
    Icons.event_busy,
    'فيه إيصالات من يوم تاني',
    'Receipts from another day',
    'تاريخ بعض الإيصالات مختلف عن يوم باقي الملف، فممكن تكون اتضافت بالغلط أو الملف فيه أكتر من يوم.',
    'Some receipts have a different date from the rest of the file; they may have been added by mistake or the file spans more than one day.',
    'راجع التواريخ المذكورة، ولو الملف مش بتاع اليوم علّمه غلط ✗.',
    'Check the dates listed; if the file is not for this day, mark it wrong ✗.',
  ),
  _NoteKind(
    'machconf',
    2,
    Icons.compare_arrows,
    'تعارض في رقم الماكينة',
    'Machine mismatch',
    'اسم الملف اتحدد لماكينة، لكن الإيصالات جواه بتقول إنها ماكينة تانية.',
    'The file was named for one machine, but the receipts inside belong to another machine.',
    'استخدم "تحديد الماكينة" من القايمة واختار الماكينة الصح.',
    'Use "Assign machine" from the menu and pick the right machine.',
  ),
  _NoteKind(
    'readfail',
    2,
    Icons.error_outline,
    'فشل في قراءة صفحات',
    'Pages failed to read',
    'التطبيق ما قدرش يقرا صفحة أو أكتر (أو اتقفل أثناء العد)، فالعدد ممكن يكون ناقص.',
    'The app could not read one or more pages (or it closed during counting), so the count may be incomplete.',
    'اضغط "إعادة العد" وبعدين "فحص إيصالات الدفع". لو اتكرر راجع الملف بنفسك.',
    'Tap "Recount" then "Scan payment receipts". If it repeats, check the file yourself.',
  ),
  _NoteKind(
    'emptypages',
    1,
    Icons.insert_drive_file_outlined,
    'صفحات من غير إيصالات',
    'Pages without receipts',
    'فيه صفحات في الملف التطبيق ما لقاش فيها أي إيصال (ممكن تكون صفحة فاضية أو صورة مش واضحة).',
    'Some pages had no receipts detected (they may be blank or unclear).',
    'افتح الصفحات المذكورة وتأكد إنها فعلاً فاضية.',
    'Open the listed pages and make sure they are really empty.',
  ),
  _NoteKind(
    'methoddiff',
    1,
    Icons.difference_outlined,
    'تضارب بين طريقتين للعد',
    'Two counting methods disagree',
    'التطبيق بيعد بطريقتين للتأكد، وفي صفحات معينة النتيجة اختلفت.',
    'The app counts with two methods to double-check, and on some pages the results differ.',
    'راجع الصفحات المذكورة لو العدد مهم ليك.',
    'Check the listed pages if the exact count matters.',
  ),
  _NoteKind(
    'dup',
    0,
    Icons.content_copy,
    'إيصال متكرر (للمعرفة)',
    'Duplicate receipt (info)',
    'نفس رقم الإيصال (RRN) ظهر أكتر من مرة في الملف، يعني غالباً اتصوّر مرتين أو اتحط مرتين. التطبيق ما خصمهوش من العدد. بيتكشف بس لو رقم الإيصال اتقرا في النسختين.',
    'The same receipt number (RRN) appears more than once in the file, so it was probably photographed or inserted twice. It is NOT subtracted from the count. Only detected when the number was read on both copies.',
    'افتح الصفحات المذكورة وشوف الإيصال. لو فعلاً مكرر احسب الفرق بنفسك أو امسح الصفحة.',
    'Open the listed pages and look. If it really is a duplicate, adjust the count yourself or remove the page.',
  ),
  _NoteKind(
    'nonpay',
    0,
    Icons.info_outline,
    'مستند إقفال أو ملخص',
    'Closing or summary document',
    'الملف فيه إيصال إقفال أو ملخص أو إعادة طباعة. التطبيق تجاهله ومش محسوب في العدد.',
    'The file contains a closing, summary or reprint receipt. The app ignored it and it is not counted.',
    'مفيش حاجة مطلوبة، ده طبيعي.',
    'Nothing to do, this is normal.',
  ),
  _NoteKind(
    'nofile',
    2,
    Icons.folder_off_outlined,
    'الملف الأصلي مش موجود',
    'Original file not found',
    'الملف اتمسح أو اتنقل من مكانه، فالتطبيق مش قادر يعدّه.',
    'The file was deleted or moved, so the app cannot count it.',
    'رجّع الملف مكانه أو اعمل فحص من جديد.',
    'Put the file back or scan again.',
  ),
  _NoteKind(
    'datefail',
    1,
    Icons.calendar_month_outlined,
    'التاريخ مش واضح',
    'Date not clear',
    'التطبيق ما قدرش يقرا تاريخ اليوم من الملف.',
    'The app could not read the date from the file.',
    'افتح الملف وتأكد من التاريخ بنفسك.',
    'Open the file and check the date yourself.',
  ),
  _NoteKind(
    'namefail',
    2,
    Icons.drive_file_rename_outline,
    'فشلت التسمية',
    'Naming failed',
    'التطبيق ما قدرش يتعرف على الماكينة فمسمّاش الملف.',
    'The app could not identify the machine so it did not rename the file.',
    'استخدم "تحديد الماكينة" من القايمة.',
    'Use "Assign machine" from the menu.',
  ),
  _NoteKind(
    'idweak',
    2,
    Icons.help_outline,
    'الماكينة مش مؤكدة',
    'Machine not confirmed',
    'رقم الماكينة (Terminal ID) ما اتقراش بوضوح، فالتطبيق خمّن الماكينة من بيانات تانية أو لقاها في أكتر من ملف.',
    'The Terminal ID was not read clearly, so the app guessed the machine from other data or found it in more than one file.',
    'اتأكد من الماكينة، ولو غلط استخدم "تحديد الماكينة".',
    'Verify the machine; if wrong, use "Assign machine".',
  ),
  _NoteKind(
    'other',
    1,
    Icons.report_problem_outlined,
    'ملاحظة تانية',
    'Other note',
    'ملاحظة من التطبيق مش متصنفة.',
    'An unclassified note from the app.',
    'اقراها وقرر لو محتاجة مراجعة.',
    'Read it and decide whether it needs review.',
  ),
];

final List<List<Object>> _noteRules = [
  [RegExp(r'^العدد \d+ بس التسلسل'), 'seq'],
  [RegExp(r'مش تبع نفس اليوم'), 'otherday'],
  [RegExp(r'العد لقى ماكينة'), 'machconf'],
  [RegExp(r'صفحة فشلت قراءتها|فشل العد|العد وقف'), 'readfail'],
  [RegExp(r'صفحات ما لقيتش فيها إيصالات'), 'emptypages'],
  [RegExp(r'^إيصال متكرر'), 'dup'],
  [RegExp(r'الطريقتين اختلفوا|طرق العد اختلفت'), 'methoddiff'],
  [RegExp(r'إقفال/ملخص'), 'nonpay'],
  [RegExp(r'الملف الأصلي مش موجود'), 'nofile'],
  [RegExp(r'مش قادر أعرف التاريخ'), 'datefail'],
  [RegExp(r'فشل التسمية|فشل التعريف'), 'namefail'],
  [
    RegExp(
      r'Terminal ID|مش واضح|مش قادر أعرف الماكينة|نفس ماكينة|اتعرفت كمان|الوحدة اتحددت',
    ),
    'idweak',
  ],
];

_NoteKind _noteKindOf(String n) {
  for (final r in _noteRules) {
    if ((r[0] as RegExp).hasMatch(n)) {
      return _kNoteKinds.firstWhere((k) => k.key == r[1]);
    }
  }
  return _kNoteKinds.last;
}

// طول تسلسل الـ RRN بس لو أرقام RRN اتقرت لـ 80% من الإيصالات على الأقل (نفس شرط ملاحظة التسلسل).
// لو القراءة أقل من كده، المدى المحسوب من كام رقم مقروء مالوش معنى (مثلاً "زيادة 129") فمش بنعرضه كفرق.
int? _seqLenReliable(MResult r) {
  final s = _statsOf(r);
  if (s.seqLen == null || s.full == null || r.count <= 0) return null;
  if (s.full! < r.count * 0.8) return null;
  return s.seqLen;
}

class _MStats {
  int? pages, full, partial, seqMin, seqMax, seqLen;
}

_MStats _statsOf(MResult r) {
  final s = _MStats();
  final d = r.detail;
  int? g(RegExp re) {
    final m = re.firstMatch(d);
    return m == null ? null : int.tryParse(m.group(1)!);
  }

  s.pages = g(RegExp(r'(\d+)\s*صفحة'));
  s.full = g(RegExp(r'RRN\s*(?:مقروء|كامل)\s*(\d+)'));
  s.partial = g(RegExp(r'ناقص القراءة\s*(\d+)'));
  final m = RegExp(r'التسلسل\s*(\d+)-(\d+)\s*\((\d+)\)').firstMatch(d);
  if (m != null) {
    s.seqMin = int.tryParse(m.group(1)!);
    s.seqMax = int.tryParse(m.group(2)!);
    s.seqLen = int.tryParse(m.group(3)!);
  }
  return s;
}

class _St {
  final String ar, en;
  final MaterialColor color;
  const _St(this.ar, this.en, this.color);
}

_St _statusOf(MResult r) {
  if (r.excluded) return const _St('مستبعد', 'Excluded', Colors.grey);
  if (r.pending)
    return const _St('لسه ما اتعدّش', 'Not counted yet', Colors.blueGrey);
  if (r.verdict > 0)
    return const _St('اتراجع: صح', 'Reviewed: OK', kOk);
  if (r.ok && r.softWarn)
    return const _St(
      'سليم ⚠️ فرق بسيط',
      'OK ⚠️ small difference',
      kWarn,
    );
  if (r.ok) return const _St('سليم', 'OK', kOk);
  return const _St('محتاج مراجعة', 'Needs review', kReviewTone);
}

// الباتش = العدد اللي مكتوب في خانة "الصح" (من إيصال الباتش)، والفعلي = العدد اللي التطبيق عدّه
int? _batchManual(MResult r) => int.tryParse(r.ctl.text.trim());
int? _batchAutoOf(MResult r) =>
    r.orderNum == null ? null : closingTxn.value[r.orderNum!];
int? _batchOf(MResult r) => _batchManual(r) ?? _batchAutoOf(r);
bool _batchIsAuto(MResult r) =>
    _batchManual(r) == null && _batchAutoOf(r) != null;

// مطابقة الباتش: لو انت راجعت الملف يدوي وعلّمته صح ✓ يتحسب مطابق (أخضر) حتى لو العدد المقروء مختلف عن رقم الباتش.
// null = مفيش حاجة نقارنها. الرقم اللي بتكتبه بإيدك في خانة "الصح" بيغلب الرقم التلقائي من التقفيل.
bool? _batchMatch(MResult r) {
  if (r.excluded || r.pending) return null;
  if (r.verdict > 0) return true;
  final d = _batchDiff(r);
  return d == null ? null : d == 0;
}

int? _batchDiff(MResult r) {
  final b = _batchOf(r);
  if (b == null || r.pending || r.excluded) return null;
  return b - r.count;
}

String _diffText(BuildContext c, int d) => d == 0
    ? _l(c, 'مطابق ✓', 'Match ✓')
    : (d > 0
          ? _l(c, 'ناقص $d', 'Missing $d')
          : _l(c, 'زيادة ${-d}', 'Extra ${-d}'));

MaterialColor _diffColor(int d) => d == 0
    ? kOk
    : (d.abs() < kSoftGap ? kWarn : (d > 0 ? kErr : kReviewTone));

// فرق الباتش بسيط (أقل من kSoftGap): تحذير أصفر بدل الأحمر
bool _batchSoft(MResult r) {
  if (r.verdict != 0) return false;
  final d = _batchDiff(r);
  return d != null && d != 0 && d.abs() < kSoftGap;
}

String _mSummary(BuildContext c, MResult r) {
  if (r.excluded) return _l(c, 'مستبعد (علامة غلط)', 'Excluded (marked wrong)');
  if (r.pending)
    return _l(
      c,
      'لسه ما اتعدّش (اضغط فحص إيصالات الدفع)',
      'Not counted yet (tap Scan payment receipts)',
    );
  // الأرقام دايماً إنجليزي (Dart بيكتب الأرقام ASCII حتى لو الواجهة عربي)
  final manual = _batchManual(r);
  final n = r.orderNum;
  final batch = manual ?? (n == null ? null : batchTxnByNum[n]);
  final sys = n == null ? null : sysTxnByNum[n];
  String v(int? x) => x == null ? '—' : '$x';
  // ملاحظة: رسالة "فرق بسيط - سليم" بقت بتظهر جوه تفاصيل الكارت بس
  return '${_l(c, 'عدد الإيصالات', 'Receipts')}: ${r.count}\n'
      '${_l(c, 'الباتش', 'Batch')}: ${v(batch)}\n'
      '${_l(c, 'السيستم', 'System')}: ${v(sys)}';
}

// ───────── كارت الماكينة (تاب إيصالات الدفع): مربعات أرقام + شارات ─────────
int? _mBatchShown(MResult r) {
  final manual = _batchManual(r);
  final n = r.orderNum;
  return manual ?? (n == null ? null : batchTxnByNum[n]);
}

int? _mSysShown(MResult r) =>
    r.orderNum == null ? null : sysTxnByNum[r.orderNum!];

class _MName {
  final String order, unit, date;
  final String? idx;
  const _MName(this.order, this.unit, this.idx, this.date);
}

// اسم الملف: رقم.الوحدة[.ترتيب].يوم.يوم.شهر  ←  بنفصله علشان نعرضه على سطرين
_MName? _splitMName(String? name) {
  if (name == null) return null;
  final parts = name.split('.');
  final di = parts.lastIndexOf('يوم');
  if (di < 2 || parts.length - di < 3) return null;
  var head = parts.sublist(1, di);
  String? idx;
  if (head.length >= 2 && RegExp(r'^\d+$').hasMatch(head.last)) {
    idx = head.last;
    head = head.sublist(0, head.length - 1);
  }
  return _MName(
    parts.first,
    head.join(' '),
    idx,
    '${parts[di + 1]}.${parts[di + 2]}',
  );
}

Widget _mTitle(BuildContext c, MResult r) {
  final n = _splitMName(r.newName);
  final cs = Theme.of(c).colorScheme;
  final main = n == null
      ? (r.newName ?? '؟ ${r.pdfName}')
      : '${n.unit}${n.idx != null ? ' ${n.idx}' : ''}';
  // سطر واحد: الاسم + (ماكينة • التاريخ) بخط صغير جنبه
  return Row(
    children: [
      if (r.softWarn)
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 4),
          child: Icon(
            Icons.warning_amber,
            size: 16,
            color: _tintBorder(c, kWarn),
          ),
        ),
      Flexible(
        child: w.Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: tr(main),
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: kFsMd,
                  decoration: r.excluded ? TextDecoration.lineThrough : null,
                ),
              ),
              if (n != null)
                TextSpan(
                  text:
                      '   ${_l(c, 'ماكينة', 'Machine')} ${n.order} • ${n.date}',
                  style: TextStyle(fontSize: kFsXs, color: cs.onSurfaceVariant),
                ),
            ],
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
      if (!r.ok && !r.excluded)
        Padding(
          padding: const EdgeInsetsDirectional.only(start: 6),
          child: Icon(Icons.swipe, size: 14, color: cs.onSurfaceVariant),
        ),
    ],
  );
}

Widget _statBox(
  BuildContext c,
  String label,
  String value,
  MaterialColor? tone,
) {
  final cs = Theme.of(c).colorScheme;
  return Expanded(
    child: Container(
      padding: const EdgeInsets.symmetric(vertical: 3, horizontal: 4),
      decoration: BoxDecoration(
        color: tone == null
            ? cs.surfaceContainerHighest.withAlpha(120)
            : _tintBg(c, tone),
        borderRadius: BorderRadius.circular(8),
        border: tone == null
            ? null
            : Border.all(color: _tintBorder(c, tone), width: 0.8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            value,
            style: TextStyle(
              fontSize: kFsMd,
              fontWeight: FontWeight.bold,
              color: tone == null ? null : _tintFg(c, tone),
            ),
          ),
          Text(
            label,
            style: TextStyle(fontSize: kFsXs, color: cs.onSurfaceVariant),
          ),
        ],
      ),
    ),
  );
}

// شارة تحذير صغيرة (بدل سطور النص الطويلة)
Widget _flagChip(BuildContext c, String text, MaterialColor col) => Container(
  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
  decoration: BoxDecoration(
    color: _tintBg(c, col),
    border: Border.all(color: _tintBorder(c, col), width: 0.8),
    borderRadius: BorderRadius.circular(12),
  ),
  child: Text(
    text,
    style: TextStyle(
      fontSize: kFsXs,
      fontWeight: FontWeight.bold,
      color: _tintFg(c, col),
    ),
  ),
);

Widget _mSubtitle(BuildContext c, MResult r, bool busy) {
  final cs = Theme.of(c).colorScheme;
  if (r.excluded || r.pending) {
    return Text(
      r.pending && busy
          ? _l(c, 'بيتعدّ...', 'Counting...')
          : (r.pending
                ? _l(c, 'لسه ما اتعدّش', 'Not counted yet')
                : _mSummary(c, r)),
      style: TextStyle(fontSize: kFsSm, color: cs.onSurfaceVariant),
    );
  }
  final match = _batchMatch(r);
  final soft = _batchSoft(r);
  final batch = _mBatchShown(r);
  final sys = _mSysShown(r);
  final seqLen = _seqLenReliable(r);
  String v(int? x) => x == null ? '—' : '$x';
  MaterialColor? gap(int? x) {
    if (r.verdict > 0 || x == null || x == r.count) return null;
    return (x - r.count).abs() < kSoftGap ? kWarn : kErr;
  }

  // الزيادة والنقص بالرقم: المتوقع - الفعلي (موجب = ناقص، سالب = زيادة)
  final gaps = <Widget>[];
  if (r.verdict <= 0) {
    void addGap(String src, int? expected) {
      if (expected == null) return;
      final d = expected - r.count;
      if (d == 0) return;
      gaps.add(
        _flagChip(
          c,
          '$src: ${_diffText(c, d)}',
          d.abs() < kSoftGap ? kWarn : kErr,
        ),
      );
    }

    addGap(_l(c, 'عن الباتش', 'vs batch'), batch);
    addGap(_l(c, 'عن السيستم', 'vs system'), sys);
    addGap(_l(c, 'عن التسلسل', 'vs sequence'), seqLen);
  }
  final hasNotes = r.notes.any((n) => _noteKindOf(n).sev > 0);

  final MaterialColor? cTone = r.verdict > 0
      ? kOk
      : (match == null
            ? null
            : (match ? kOk : (soft ? kWarn : kErr)));
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Padding(
        padding: const EdgeInsets.only(top: 3),
        child: Row(
          children: [
            _statBox(c, _l(c, 'الإيصالات', 'Receipts'), '${r.count}', cTone),
            const SizedBox(width: 6),
            _statBox(c, _l(c, 'الباتش', 'Batch'), v(batch), gap(batch)),
            const SizedBox(width: 6),
            _statBox(c, _l(c, 'السيستم', 'System'), v(sys), gap(sys)),
          ],
        ),
      ),
      // نفس الشكل لكل الكروت: المربعات التلاتة + صف شارات دايماً (شارة "سليم" لو مفيش حاجة)
      Padding(
        padding: const EdgeInsets.only(top: 4),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 22),
          child: Wrap(
            spacing: 6,
            runSpacing: 4,
            children: [
              ...gaps,
              if (r.verdict > 0)
                _flagChip(
                  c,
                  _l(c, '✓ اتراجع: صح', '✓ Reviewed: OK'),
                  kOk,
                ),
              if (gaps.isEmpty && !hasNotes && r.ok && r.verdict <= 0)
                _flagChip(c, _l(c, '✓ سليم', '✓ OK'), kOk),
              if (hasNotes)
                _flagChip(
                  c,
                  _l(
                    c,
                    '⚠️ ${r.notes.where((n) => _noteKindOf(n).sev > 0).length} ملاحظة',
                    '⚠️ ${r.notes.where((n) => _noteKindOf(n).sev > 0).length} note(s)',
                  ),
                  kReviewTone,
                ),
            ],
          ),
        ),
      ),
    ],
  );
}

Color _mStripColor(MResult r) {
  if (r.excluded) return Colors.grey;
  if (r.pending) return Colors.blueGrey;
  final m = _batchMatch(r);
  if (r.verdict > 0 || m == true) return kOk;
  if (m == false) return _batchSoft(r) ? kWarn : kErr;
  return r.ok ? kOk : kReviewTone;
}

Color _itemStatusColor(ReceiptItem i) {
  if (i.reprintSummary) return kErr;
  if (i.needsReview) return kReviewTone;
  if (i.ignoredDoc || i.ign == 'drop' || i.userExcluded) return Colors.grey;
  if (i.tid != null && i.amount > 0) return kOk;
  return kErr;
}

// ───────── أدوات القوائم: عدّاد المراجعة + بحث + ترتيب + حالة فاضية + هيكل تحميل ─────────
// true = كل صفحة في الـ PDF بنسبة الباتش نفسه (بتملا عرض الشاشة من غير تكبير).
// false = رجوع لصفحات A4 زي الأول.
const bool kFitPageToReceipt = true;

// بيقرا أبعاد صورة JPEG من الهيدر من غير ما يفكها. null لو مش JPEG.
List<int>? _jpegSize(Uint8List b) {
  if (b.length < 4 || b[0] != 0xFF || b[1] != 0xD8) return null;
  var i = 2;
  while (i + 9 < b.length) {
    if (b[i] != 0xFF) {
      i++;
      continue;
    }
    final m = b[i + 1];
    if (m == 0xFF) {
      i++;
      continue;
    }
    if (m == 0xD8 || m == 0x01 || (m >= 0xD0 && m <= 0xD7)) {
      i += 2;
      continue;
    }
    if (m >= 0xC0 && m <= 0xCF && m != 0xC4 && m != 0xC8 && m != 0xCC) {
      final h = (b[i + 5] << 8) | b[i + 6];
      final w0 = (b[i + 7] << 8) | b[i + 8];
      return (w0 > 0 && h > 0) ? <int>[w0, h] : null;
    }
    i += 2 + ((b[i + 2] << 8) | b[i + 3]);
  }
  return null;
}

void _stableSort<T>(List<T> l, int Function(T, T) cmp) {
  final idx = <T, int>{for (var i = 0; i < l.length; i++) l[i]: i};
  l.sort((a, b) {
    final c = cmp(a, b);
    return c != 0 ? c : idx[a]!.compareTo(idx[b]!);
  });
}

Widget _listTools(
  BuildContext context, {
  required int remaining,
  required int total,
  required TextEditingController controller,
  required void Function(String) onQuery,
  required int sort,
  required List<String> sortLabels,
  required void Function(int) onSort,
}) {
  final cs = Theme.of(context).colorScheme;
  final done = total - remaining;
  final allOk = remaining == 0;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (total > 0)
        Padding(
          padding: const EdgeInsets.only(top: 6, bottom: 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: w.Text(
                      allOk
                          ? _l(
                              context,
                              '✅ كله تمام - مفيش حاجة للمراجعة',
                              '✅ All good - nothing to review',
                            )
                          : _l(
                              context,
                              'فاضل $remaining للمراجعة من $total',
                              '$remaining left to review of $total',
                            ),
                      style: TextStyle(
                        fontSize: kFsSm,
                        fontWeight: FontWeight.bold,
                        color: allOk
                            ? _tintFg(context, kOk)
                            : _tintFg(context, kReviewTone),
                      ),
                    ),
                  ),
                  w.Text(
                    '${(done * 100 / total).round()}%',
                    style: TextStyle(fontSize: kFsSm, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: done / total,
                  minHeight: 6,
                  color: allOk
                      ? _tone(context, kOk)
                      : _tone(context, kReviewTone),
                ),
              ),
            ],
          ),
        ),
      Row(
        children: [
          Expanded(
            child: SizedBox(
              height: 40,
              child: TextField(
                controller: controller,
                onChanged: onQuery,
                style: const TextStyle(fontSize: kFsMd),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: _l(
                    context,
                    'بحث: وحدة / رقم ماكينة / مبلغ',
                    'Search: unit / machine / amount',
                  ),
                  prefixIcon: const Icon(Icons.search, size: 20),
                  suffixIcon: controller.text.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close, size: 18),
                          onPressed: () {
                            controller.clear();
                            onQuery('');
                          },
                        ),
                  contentPadding: const EdgeInsets.symmetric(vertical: 8),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(20),
                  ),
                ),
              ),
            ),
          ),
          PopupMenuButton<int>(
            tooltip: _l(context, 'ترتيب', 'Sort'),
            icon: Icon(Icons.sort, color: sort == 0 ? null : cs.primary),
            onSelected: onSort,
            itemBuilder: (_) => [
              for (var i = 0; i < sortLabels.length; i++)
                CheckedPopupMenuItem<int>(
                  value: i,
                  checked: sort == i,
                  child: w.Text(sortLabels[i]),
                ),
            ],
          ),
        ],
      ),
      const SizedBox(height: 4),
    ],
  );
}

Widget _emptyState(
  BuildContext context,
  IconData icon,
  String title,
  String sub, {
  String? actionLabel,
  VoidCallback? onAction,
}) {
  final cs = Theme.of(context).colorScheme;
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 24),
    child: Column(
      children: [
        Container(
          width: 64,
          height: 64,
          decoration: BoxDecoration(
            color: cs.primary.withAlpha(30),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: cs.primary.withAlpha(80)),
          ),
          child: Icon(icon, size: 30, color: cs.primary),
        ),
        const SizedBox(height: 14),
        w.Text(
          title,
          textAlign: TextAlign.center,
          style: const TextStyle(fontSize: kFsLg, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 4),
        w.Text(
          sub,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: kFsSm,
            height: 1.4,
            color: cs.onSurfaceVariant,
          ),
        ),
        if (actionLabel != null && onAction != null) ...[
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: onAction,
            icon: const Icon(Icons.play_arrow_rounded),
            label: w.Text(actionLabel),
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 46),
              padding: const EdgeInsets.symmetric(horizontal: 24),
            ),
          ),
        ],
      ],
    ),
  );
}

// هيكل تحميل نابض أثناء أول فحص (بدل قائمة فاضية)
class _SkeletonList extends StatefulWidget {
  const _SkeletonList();
  @override
  State<_SkeletonList> createState() => _SkeletonListState();
}

class _SkeletonListState extends State<_SkeletonList>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final base = cs.surfaceContainerHighest;
    Widget bar(double wd, double h) => Container(
      width: wd,
      height: h,
      decoration: BoxDecoration(
        color: base,
        borderRadius: BorderRadius.circular(6),
      ),
    );
    return FadeTransition(
      opacity: Tween<double>(begin: 0.35, end: 1).animate(_c),
      child: Column(
        children: [
          for (var i = 0; i < 4; i++)
            Card(
              margin: const EdgeInsets.symmetric(vertical: 4),
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    Container(
                      width: 48,
                      height: 48,
                      decoration: BoxDecoration(
                        color: base,
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          bar(140, 14),
                          const SizedBox(height: 8),
                          bar(double.infinity, 28),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// أزرار كبيرة لتقرير الإيصال (صح / غلط) + أزرار ثانوية
Widget _bigVerdict(
  BuildContext c,
  IconData icon,
  String label,
  MaterialColor col,
  VoidCallback? onTap, {
  bool selected = false,
}) => FilledButton.icon(
  onPressed: onTap,
  icon: Icon(icon, size: 24),
  label: w.Text(label),
  style: FilledButton.styleFrom(
    minimumSize: const Size(0, 58),
    textStyle: const TextStyle(fontSize: kFsLg, fontWeight: FontWeight.bold),
    backgroundColor: selected ? col.shade700 : _tintBg(c, col, strong: true),
    foregroundColor: selected ? Colors.white : _tintFg(c, col),
  ),
);

Widget _bigAct(IconData icon, String label, VoidCallback? onTap) =>
    FilledButton.tonalIcon(
      onPressed: onTap,
      icon: Icon(icon, size: 22),
      label: w.Text(label),
      style: FilledButton.styleFrom(
        minimumSize: const Size(0, 50),
        padding: const EdgeInsets.symmetric(horizontal: 20),
        textStyle: const TextStyle(fontSize: kFsMd, fontWeight: FontWeight.w600),
      ),
    );

Widget _statusChip(BuildContext c, _St st) => Container(
  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
  decoration: BoxDecoration(
    color: _tintBg(c, st.color),
    borderRadius: BorderRadius.circular(20),
    border: Border.all(color: _tintBorder(c, st.color)),
  ),
  child: w.Text(
    _l(c, st.ar, st.en),
    style: TextStyle(
      fontSize: kFsSm,
      fontWeight: FontWeight.bold,
      color: _tintFg(c, st.color),
    ),
  ),
);

class ReceiptReportPage extends StatefulWidget {
  final MResult r;
  final bool canEdit;
  final VoidCallback onChanged;
  final VoidCallback onOpenPdf;
  final VoidCallback onRecount;
  final void Function(int) onVerdict;
  const ReceiptReportPage({
    super.key,
    required this.r,
    required this.canEdit,
    required this.onChanged,
    required this.onOpenPdf,
    required this.onRecount,
    required this.onVerdict,
  });

  @override
  State<ReceiptReportPage> createState() => _ReceiptReportPageState();
}

class _ReceiptReportPageState extends State<ReceiptReportPage> {
  @override
  Widget build(BuildContext context) {
    AppSettings.of(context);
    final r = widget.r;
    final cs = Theme.of(context).colorScheme;
    final st = _statusOf(r);
    final stats = _statsOf(r);
    final bd = _batchDiff(r);
    final bt = _batchOf(r);
    final can = widget.canEdit;
    final groups = <String, List<String>>{};
    for (final n in r.notes) {
      groups.putIfAbsent(_noteKindOf(n).key, () => <String>[]).add(n);
    }
    final kinds =
        groups.keys
            .map((k) => _kNoteKinds.firstWhere((e) => e.key == k))
            .toList()
          ..sort((a, b) => b.sev.compareTo(a.sev));
    final attention = kinds.where((k) => k.sev > 0).toList();
    final infos = kinds.where((k) => k.sev == 0).toList();

    Widget section(String t, List<Widget> kids) => Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            w.Text(
              t,
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: kFsMd),
            ),
            const SizedBox(height: 8),
            ...kids,
          ],
        ),
      ),
    );
    Widget kv(String k, String v, {Color? color}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(
            child: w.Text(
              k,
              style: TextStyle(fontSize: kFsMd, color: cs.onSurfaceVariant),
            ),
          ),
          w.Text(
            v,
            style: TextStyle(
              fontSize: kFsMd,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
        ],
      ),
    );
    String pad6(int? n) => (n ?? 0).toString().padLeft(6, '0');

    // مربع رقم كبير في الخلاصة
    Widget big(
      String label,
      String value,
      MaterialColor c, {
      double size = 22,
    }) => Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
        decoration: BoxDecoration(
          color: _tintBg(context, c, soft: true),
          border: Border.all(color: _tintBorder(context, c)),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          children: [
            w.Text(
              value,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: size,
                fontWeight: FontWeight.bold,
                color: _tintFg(context, c),
              ),
            ),
            const SizedBox(height: 2),
            w.Text(
              label,
              style: TextStyle(fontSize: kFsXs, color: _tintFg(context, c)),
            ),
          ],
        ),
      ),
    );

    // جملة واحدة بسيطة تقول الوضع إيه
    final String plain;
    if (r.pending) {
      plain = _l(
        context,
        'الملف لسه ما اتعدّش.',
        'This file has not been counted yet.',
      );
    } else if (r.verdict > 0) {
      plain = _l(
        context,
        'انت راجعته وعلّمته صح ✓.',
        'You reviewed it and marked it OK ✓.',
      );
    } else if (bt == null || bd == null) {
      plain = _l(
        context,
        'مفيش باتش للمقارنة. اكتب الباتش تحت لو عايز تقارن.',
        'No batch to compare with. Enter the batch below to compare.',
      );
    } else if (bd == 0) {
      plain = _l(
        context,
        'العدد مطابق للباتش، مفيش حاجة مطلوبة.',
        'The count matches the batch. Nothing to do.',
      );
    } else if (attention.isEmpty) {
      plain = _l(
        context,
        'فيه فرق عن الباتش. افتح الملف وراجع.',
        'There is a difference from the batch. Open the file and check.',
      );
    } else {
      plain = _l(
        context,
        'فيه فرق عن الباتش، وتحت ${attention.length} حاجة تستاهل تبص عليها.',
        'There is a difference from the batch; see the ${attention.length} item(s) below.',
      );
    }
    final MaterialColor diffCol = r.verdict > 0
        ? kOk
        : (bd == null ? Colors.blueGrey : _diffColor(bd));

    Widget noteCard(_NoteKind k) {
      final MaterialColor col = k.sev == 2
          ? kErr
          : (k.sev == 1 ? kReviewTone : kInfo);
      return Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
        decoration: BoxDecoration(
          color: _tintBg(context, col, soft: true),
          border: Border.all(color: _tintBorder(context, col)),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(k.icon, size: 20, color: _tintFg(context, col)),
                const SizedBox(width: 8),
                Expanded(
                  child: w.Text(
                    _l(context, k.titleAr, k.titleEn),
                    style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: _tintFg(context, col),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            for (final n in groups[k.key]!)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text('• $n', style: const TextStyle(fontSize: kFsMd)),
              ),
            const SizedBox(height: 4),
            w.Text(
              '${_l(context, 'تعمل إيه؟', 'What to do')}: ${_l(context, k.fixAr, k.fixEn)}',
              style: const TextStyle(fontSize: kFsMd, fontWeight: FontWeight.bold),
            ),
            Theme(
              data: Theme.of(context)
                  .copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(bottom: 8),
                dense: true,
                title: w.Text(
                  _l(context, 'ليه الملاحظة دي؟', 'Why this note?'),
                  style: const TextStyle(fontSize: kFsSm),
                ),
                children: [
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: w.Text(
                      _l(context, k.whyAr, k.whyEn),
                      style: const TextStyle(fontSize: kFsSm),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final numbers = <Widget>[
      kv(
        _l(context, 'عدد المعاملات المعدودة', 'Counted transactions'),
        r.pending ? '—' : '${r.count}',
      ),
      if (stats.pages != null)
        kv(_l(context, 'عدد الصفحات', 'Pages'), '${stats.pages}'),
      if (stats.full != null)
        kv(
          _l(context, 'إيصالات مقروءة كاملة', 'Fully read receipts'),
          '${stats.full}',
        ),
      if (stats.partial != null)
        kv(
          _l(context, 'إيصالات ناقصة القراءة', 'Partially read receipts'),
          '${stats.partial}',
          color: stats.partial! > 0 ? kReviewTone : null,
        ),
      if (stats.seqMin != null)
        kv(
          _l(context, 'تسلسل الإيصالات', 'Receipt sequence'),
          '${pad6(stats.seqMin)} ... ${pad6(stats.seqMax)}',
          color: _tone(context, kInfo),
        ),
      if (stats.seqLen != null)
        kv(
          _l(context, 'العدد المتوقع من التسلسل', 'Expected from sequence'),
          '${stats.seqLen}',
        ),
      if (stats.seqLen != null && !r.pending && _seqLenReliable(r) == null)
        kv(
          _l(context, 'الفرق عن التسلسل', 'Difference from sequence'),
          _l(
            context,
            'مش محسوب: أرقام RRN المقروءة قليلة (${stats.full ?? 0} من ${r.count})',
            'Not computed: too few RRNs read (${stats.full ?? 0} of ${r.count})',
          ),
        ),
      if (stats.seqLen != null && !r.pending && _seqLenReliable(r) != null)
        kv(
          _l(context, 'الفرق عن التسلسل', 'Difference from sequence'),
          r.count == stats.seqLen
              ? _l(context, 'مطابق ✓', 'Match ✓')
              : '${r.count - stats.seqLen!}  (الفعلي - المتوقع)',
          color: r.count == stats.seqLen
              ? _tone(context, kOk)
              : _tone(context, kReviewTone),
        ),
    ];

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 54,
        title: w.Text(_l(context, 'تقرير الإيصال', 'Receipt report')),
        actions: const [HeaderButtons()],
      ),
      body: ListView(
        padding: const EdgeInsets.all(8),
        children: [
          // 1) مين الملف وحالته
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          r.newName ?? '؟ ${r.pdfName}',
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: kFsLg,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _statusChip(context, st),
                    ],
                  ),
                  const SizedBox(height: 4),
                  w.Text(
                    '${_l(context, 'الملف الأصلي', 'Original file')}: ${r.pdfName}',
                    style: TextStyle(fontSize: kFsSm, color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
          // 2) الخلاصة: التلات أرقام + جملة واحدة
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      big(
                        _l(context, 'العدد الفعلي', 'Actual'),
                        r.pending ? '—' : '${r.count}',
                        kInfo,
                      ),
                      const SizedBox(width: 8),
                      big(
                        _l(context, 'الباتش', 'Batch'),
                        bt == null ? '—' : '$bt',
                        Colors.blueGrey,
                      ),
                      const SizedBox(width: 8),
                      big(
                        _l(context, 'الفرق', 'Difference'),
                        r.pending || bd == null ? '—' : _diffText(context, bd),
                        diffCol,
                        size: 15,
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  w.Text(plain, style: const TextStyle(fontSize: kFsMd)),
                ],
              ),
            ),
          ),
          // 3) القرار
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: _bigVerdict(
                        context,
                        Icons.check_circle_outline,
                        _l(context, 'صح ✓', 'OK ✓'),
                        kOk,
                        !can
                            ? null
                            : () {
                                HapticFeedback.lightImpact();
                                widget.onVerdict(1);
                                setState(() {});
                              },
                        selected: r.verdict > 0,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: _bigVerdict(
                        context,
                        Icons.highlight_off,
                        _l(context, 'غلط ✗', 'Wrong ✗'),
                        kErr,
                        !can
                            ? null
                            : () {
                                HapticFeedback.lightImpact();
                                widget.onVerdict(-1);
                                setState(() {});
                              },
                        selected: r.verdict < 0,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    _bigAct(
                      Icons.picture_as_pdf,
                      _l(context, 'فتح الملف', 'Open file'),
                      widget.onOpenPdf,
                    ),
                    if (r.verdict != 0)
                      _bigAct(
                        Icons.undo,
                        _l(context, 'إلغاء العلامة', 'Clear mark'),
                        !can
                            ? null
                            : () {
                                widget.onVerdict(0);
                                setState(() {});
                              },
                      ),
                    _bigAct(
                      Icons.refresh,
                      _l(context, 'إعادة العد', 'Recount'),
                      !can
                          ? null
                          : () {
                              widget.onRecount();
                              setState(() {});
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: w.Text(
                                    _l(
                                      context,
                                      'اتعلّم للعد. ارجع واضغط "فحص إيصالات الدفع".',
                                      'Marked for counting. Go back and tap "Scan payment receipts".',
                                    ),
                                  ),
                                ),
                              );
                            },
                    ),
                  ],
                ),
              ],
            ),
          ),
          // 4) اللي محتاج انتباه (لو فيه)
          if (attention.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 6),
              child: w.Text(
                _l(context, 'محتاج انتباه', 'Needs attention'),
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: kFsMd,
                ),
              ),
            ),
            for (final k in attention) noteCard(k),
          ],
          // 5) معلومات للمعرفة بس (زي الإيصال المكرر)
          if (infos.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 4, 4, 6),
              child: w.Text(
                _l(context, 'للمعرفة بس', 'For information'),
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: kFsMd,
                ),
              ),
            ),
            for (final k in infos) noteCard(k),
          ],
          if (kinds.isEmpty)
            Container(
              margin: const EdgeInsets.only(bottom: 8),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: _tintBg(context, kOk, soft: true),
                border: Border.all(color: _tintBorder(context, kOk)),
                borderRadius: BorderRadius.circular(10),
              ),
              child: w.Text(
                _l(context, 'مفيش ملاحظات ✓', 'No notes ✓'),
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: _tintFg(context, kOk),
                ),
              ),
            ),
          // 6) الباتش اليدوي
          section(_l(context, 'تعديل الباتش', 'Edit batch'), [
            TextField(
              controller: r.ctl,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                isDense: true,
                labelText: _l(
                  context,
                  'عدد معاملات الباتش (بيتقري من التقفيل، اكتب رقم لو عايز تغيّره)',
                  'Batch transaction count (read from closing; type a number to override)',
                ),
                hintText: _batchAutoOf(r)?.toString(),
              ),
              onChanged: (_) {
                widget.onChanged();
                setState(() {});
              },
            ),
            if (bt != null && _batchIsAuto(r))
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: w.Text(
                  _l(
                    context,
                    'الباتش ده اتقرا تلقائي من التقفيل/السيستم.',
                    'This batch was read automatically from closing/system.',
                  ),
                  style: TextStyle(fontSize: kFsSm, color: cs.onSurfaceVariant),
                ),
              ),
            if (r.softWarn)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: w.Text(
                  _l(
                    context,
                    '⚠️ فرق بسيط (أقل من $kSoftGap إيصالات) - سليم ومش محتاج مراجعة',
                    '⚠️ Small difference (under $kSoftGap receipts) - OK, no review needed',
                  ),
                  style: const TextStyle(
                    fontSize: kFsSm,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
          ]),
          // مقارنة المبالغ بمبلغ الباتش
          if (!r.pending && r.amtRead > 0)
            Builder(
              builder: (context) {
                final ba = r.orderNum == null
                    ? null
                    : batchAmtByNum[r.orderNum!];
                final all = r.amtRead >= r.count && r.count > 0;
                final diff = ba == null ? null : ba - r.amtSum;
                final okAmt = diff != null && diff.abs() < 0.005;
                return section(_l(context, 'مقارنة المبالغ', 'Amount check'), [
                  kv(
                    _l(context, 'مبالغ اتقرت بوضوح', 'Amounts read clearly'),
                    '${r.amtRead} / ${r.count}',
                  ),
                  kv(
                    _l(context, 'مجموعها', 'Their sum'),
                    r.amtSum.toStringAsFixed(2),
                  ),
                  if (ba != null)
                    kv(
                      _l(context, 'مبلغ الباتش', 'Batch amount'),
                      ba.toStringAsFixed(2),
                    ),
                  if (diff != null)
                    kv(
                      _l(context, 'الفرق', 'Difference'),
                      okAmt
                          ? _l(context, 'مطابق ✓', 'Match ✓')
                          : diff.toStringAsFixed(2),
                      color: okAmt
                          ? _tone(context, kOk)
                          : (all
                                ? _tone(context, kErr)
                                : _tone(context, kReviewTone)),
                    ),
                  w.Text(
                    ba == null
                        ? _l(
                            context,
                            'مفيش مبلغ باتش مؤكد للماكينة دي للمقارنة.',
                            'No confirmed batch amount for this machine to compare.',
                          )
                        : (all
                              ? (okAmt
                                    ? _l(
                                        context,
                                        'كل المبالغ اتقرت والمجموع مطابق للباتش.',
                                        'All amounts were read and the sum matches the batch.',
                                      )
                                    : _l(
                                        context,
                                        'كل المبالغ اتقرت والمجموع مختلف: غالباً إيصال ناقص أو زيادة بقيمة الفرق.',
                                        'All amounts were read but the sum differs: likely a missing or extra receipt worth the difference.',
                                      ))
                              : _l(
                                  context,
                                  'مبالغ كتير ما اتقراتش، فالفرق هنا مش دليل. المبلغ اللي ما اتقراش = ${diff!.toStringAsFixed(2)} لو كل الإيصالات موجودة.',
                                  'Some amounts were not read, so the difference is not proof. Unread amounts would total ${diff!.toStringAsFixed(2)} if all receipts are present.',
                                )),
                    style: TextStyle(fontSize: kFsSm, color: cs.onSurfaceVariant),
                  ),
                ]);
              },
            ),
          // العدد لكل صفحة
          if (r.pageCounts.isNotEmpty)
            section(_l(context, 'العدد لكل صفحة', 'Count per page'), [
              for (final e in r.pageCounts.entries)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      w.Text(
                        _l(
                              context,
                              'صفحة رقم ${e.key} العدد ${e.value}',
                              'Page ${e.key} count ${e.value}',
                            ) +
                            (r.pageWarn.contains(e.key) ? '  ⚠️' : ''),
                        style: TextStyle(
                          fontSize: kFsMd,
                          fontWeight: r.pageWarn.contains(e.key)
                              ? FontWeight.bold
                              : FontWeight.normal,
                          color: r.pageWarn.contains(e.key)
                              ? kReviewTone
                              : null,
                        ),
                      ),
                      if (r.pageNote[e.key] != null)
                        w.Text(
                          r.pageNote[e.key]!,
                          style: TextStyle(
                            fontSize: kFsXs,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: w.Text(
                  _l(
                    context,
                    'المجموع: ${r.count}${r.pageWarn.isEmpty ? '' : '  •  ⚠️ = طرق العد اختلفت في الصفحة دي'}',
                    'Total: ${r.count}${r.pageWarn.isEmpty ? '' : '  •  ⚠️ = counting methods disagreed on this page'}',
                  ),
                  style: TextStyle(fontSize: kFsSm, color: cs.onSurfaceVariant),
                ),
              ),
            ]),
          // 7) تفاصيل فنية: مقفولة افتراضياً
          Card(
            margin: const EdgeInsets.only(bottom: 8),
            child: Theme(
              data: Theme.of(context)
                  .copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                title: w.Text(
                  _l(context, 'تفاصيل فنية', 'Technical details'),
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: kFsMd,
                  ),
                ),
                childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                children: [
                  ...numbers,
                  if (r.detail.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Text(
                        r.detail,
                        style: TextStyle(
                          fontSize: kFsXs,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
        ],
      ),
    );
  }
}

class MachinesReportPage extends StatefulWidget {
  final List<MResult> results;
  final List<String> missing;
  final Future<void> Function(MResult) openReport;
  const MachinesReportPage({
    super.key,
    required this.results,
    required this.missing,
    required this.openReport,
  });

  @override
  State<MachinesReportPage> createState() => _MachinesReportPageState();
}

class _MachinesReportPageState extends State<MachinesReportPage> {
  int filter = 0; // 0 الكل، 1 مراجعة، 2 فروق الباتش

  @override
  Widget build(BuildContext context) {
    AppSettings.of(context);
    final cs = Theme.of(context).colorScheme;
    final all = widget.results;
    final counted = all.where((r) => !r.excluded && !r.pending).toList();
    final totalTx = counted.fold<int>(0, (a, r) => a + r.count);
    final reviewN = all.where((r) => !r.ok).length;
    final excl = all.where((r) => r.excluded).length;
    final pend = all.where((r) => r.pending).length;
    final linked = counted.where((r) => _batchOf(r) != null).toList();
    final matched = linked.where((r) => _batchMatch(r) == true).length;
    final softN = linked.where(_batchSoft).length;
    final diffs = linked.length - matched - softN;
    final batchSum = linked.fold<int>(0, (a, r) => a + _batchOf(r)!);
    final actualSum = linked.fold<int>(0, (a, r) => a + r.count);
    final shown = all
        .where(
          (r) =>
              filter == 0 ||
              (filter == 1 && !r.ok) ||
              (filter == 2 && _batchMatch(r) == false && !_batchSoft(r)),
        )
        .toList();

    Widget stat(String label, String value, MaterialColor c) => Container(
      width: 108,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      decoration: BoxDecoration(
        color: _tintBg(context, c, soft: true),
        border: Border.all(color: _tintBorder(context, c)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        children: [
          w.Text(
            value,
            style: TextStyle(
              fontSize: kFsLg,
              fontWeight: FontWeight.bold,
              color: _tintFg(context, c),
            ),
          ),
          const SizedBox(height: 2),
          w.Text(
            label,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: kFsXs, color: _tintFg(context, c)),
          ),
        ],
      ),
    );
    Widget kv(String k, String v, {Color? color}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        children: [
          Expanded(
            child: w.Text(
              k,
              style: TextStyle(fontSize: kFsMd, color: cs.onSurfaceVariant),
            ),
          ),
          w.Text(
            v,
            style: TextStyle(
              fontSize: kFsMd,
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
        ],
      ),
    );

    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 54,
        title: w.Text(
          _l(context, 'تقرير إيصالات الدفع', 'Payment receipts report'),
        ),
        actions: const [HeaderButtons()],
      ),
      body: ListView(
        padding: const EdgeInsets.all(8),
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              stat(
                _l(context, 'إجمالي المعاملات', 'Total transactions'),
                '$totalTx',
                kInfo,
              ),
              stat(
                _l(context, 'ملفات', 'Files'),
                '${all.length}',
                Colors.blueGrey,
              ),
              stat(
                _l(context, 'اتعدّت', 'Counted'),
                '${counted.length}',
                kOk,
              ),
              stat(
                _l(context, 'محتاج مراجعة', 'Need review'),
                '$reviewN',
                reviewN > 0 ? kReviewTone : kOk,
              ),
              stat(_l(context, 'مستبعد', 'Excluded'), '$excl', Colors.grey),
              stat(
                _l(context, 'لسه ما اتعدّتش', 'Not counted'),
                '$pend',
                pend > 0 ? kWarn : kOk,
              ),
            ],
          ),
          const SizedBox(height: 8),
          Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  w.Text(
                    _l(context, 'ربط الباتش', 'Batch link'),
                    style: const TextStyle(
                      fontWeight: FontWeight.bold,
                      fontSize: kFsMd,
                    ),
                  ),
                  const SizedBox(height: 6),
                  if (linked.isEmpty)
                    w.Text(
                      _l(
                        context,
                        'عدد الباتش بيتقري تلقائي من إيصالات تاب التقفيل. لو ما ظهرش اكتبه في خانة "الصح" أو في تقرير الإيصال.',
                        'The batch count is read automatically from the closing tab receipts. If it is missing, type it in the "Correct" field or in the receipt report.',
                      ),
                      style: TextStyle(
                        fontSize: kFsSm,
                        color: cs.onSurfaceVariant,
                      ),
                    )
                  else ...[
                    kv(
                      _l(context, 'ماكينات مربوطة', 'Linked machines'),
                      '${linked.length} / ${counted.length}',
                    ),
                    kv(
                      _l(context, 'مطابقة', 'Matching'),
                      '$matched',
                      color: _tone(context, kOk),
                    ),
                    kv(
                      _l(context, 'فيها فرق', 'With a difference'),
                      '$diffs',
                      color: _tone(context, diffs > 0 ? kErr : kOk),
                    ),
                    if (softN > 0)
                      kv(
                        _l(
                          context,
                          'فرق بسيط (أقل من $kSoftGap) ⚠️',
                          'Small difference (under $kSoftGap) ⚠️',
                        ),
                        '$softN',
                        color: _tone(context, kWarn),
                      ),
                    kv(
                      _l(context, 'إجمالي الباتشات', 'Batch total'),
                      '$batchSum',
                    ),
                    kv(
                      _l(context, 'إجمالي الفعلي', 'Actual total'),
                      '$actualSum',
                    ),
                    kv(
                      _l(context, 'صافي الفرق', 'Net difference'),
                      _diffText(context, batchSum - actualSum),
                      color: _tintFg(context, _diffColor(batchSum - actualSum)),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (widget.missing.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: _tintBg(context, kWarn),
                border: Border.all(color: _tintBorder(context, kWarn)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: w.Text(
                '⚠️ ${_l(context, 'ماكينات ما وصلش ملفها', 'Machines with no file')} (${widget.missing.length}): ${widget.missing.join(' ، ')}',
                style: const TextStyle(fontSize: kFsMd),
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            children: [
              for (final o in [
                [0, _l(context, 'الكل', 'All')],
                [1, _l(context, 'مراجعة ($reviewN)', 'Review ($reviewN)')],
                [
                  2,
                  _l(
                    context,
                    'فروق الباتش ($diffs)',
                    'Batch differences ($diffs)',
                  ),
                ],
              ])
                ChoiceChip(
                  label: w.Text(
                    o[1] as String,
                    style: const TextStyle(fontSize: kFsMd),
                  ),
                  visualDensity: VisualDensity.compact,
                  selected: filter == o[0],
                  onSelected: (_) => setState(() => filter = o[0] as int),
                ),
            ],
          ),
          const SizedBox(height: 6),
          for (final r in shown)
            Card(
              margin: const EdgeInsets.symmetric(vertical: 2),
              child: ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                onTap: () async {
                  await widget.openReport(r);
                  if (mounted) setState(() {});
                },
                title: Text(
                  r.newName ?? '؟ ${r.pdfName}',
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                subtitle: w.Text(_mSummary(context, r)),
                trailing: _statusChip(context, _statusOf(r)),
              ),
            ),
          if (shown.isEmpty)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Center(
                child: w.Text(
                  _l(
                    context,
                    'مفيش ملفات في الفلتر ده.',
                    'No files in this filter.',
                  ),
                ),
              ),
            ),
          const SizedBox(height: 16),
        ],
      ),
    );
  }
}

class ClosingReportPage extends StatefulWidget {
  final List<ReceiptItem> items;
  final List<SysTotal> sysReads;
  final List<int> missing;
  final List<String> warnings;
  final String Function(ReceiptItem) subtitleOf;
  final Future<void> Function(ReceiptItem) onOpen;
  final Future<void> Function(SysTotal)? onOpenSys;
  final Future<void> Function()? onDayReport; // v110
  const ClosingReportPage({
    super.key,
    required this.items,
    required this.sysReads,
    required this.missing,
    required this.warnings,
    required this.subtitleOf,
    required this.onOpen,
    this.onOpenSys,
    this.onDayReport,
  });

  @override
  State<ClosingReportPage> createState() => _ClosingReportPageState();
}

class _ClosingReportPageState extends State<ClosingReportPage> {
  @override
  Widget build(BuildContext context) {
    AppSettings.of(context);
    final cs = Theme.of(context).colorScheme;
    final items = widget.items;
    final counted = items
        .where(
          (e) =>
              !e.userExcluded &&
              !e.ignoredDoc &&
              e.ign != 'drop' &&
              e.amount > 0,
        )
        .toList();
    final total = counted.fold<double>(0, (a, e) => a + e.amount);
    final review = items.where((e) => e.needsReview).toList();

    // أحدث صورة سيستم لكل (ترمنل + تاريخ)، مع إظهار الصور اللي فيها ترمنل أو مبلغ ناقص للمراجعة
    final best = <String, SysTotal>{};
    for (final s in widget.sysReads) {
      final k = (s.tid == null || s.amount == null)
          ? 'raw:${s.file}'
          : '${s.tid}|${s.date ?? ''}';
      final p = best[k];
      if (p == null || s.printed.compareTo(p.printed) > 0) best[k] = s;
    }
    final sysList = best.values.toList()
      ..sort(
        (a, b) => (terminals[a.tid]?.orderNum ?? 999).compareTo(
          terminals[b.tid]?.orderNum ?? 999,
        ),
      );
    var sysDiffs = 0;
    final sysRows = <Widget>[];
    for (final s in sysList) {
      final t = s.tid != null ? terminals[s.tid] : null;
      final nm = t != null
          ? machineLabel(t.orderNum, t.unitName)
          : (s.tid != null ? 'ترمنل ${s.tid}' : s.file);
      var tot = 0.0;
      var n = 0;
      if (t != null) {
        for (final x in counted) {
          if (x.counts && x.orderNum == t.orderNum) {
            tot += x.amount;
            n++;
          }
        }
      }
      final incomplete = s.tid == null || s.amount == null;
      final diff = incomplete ? 0.0 : round2(tot - s.amount!);
      final okMatch = !incomplete && diff == 0;
      if (!okMatch) sysDiffs++;
      final statusTxt = incomplete
          ? '⚠️ راجع'
          : (okMatch
                ? '✅ مطابق'
                : '⚠️ فرق ${diff > 0 ? '+' : ''}${diff.toStringAsFixed(2)}');
      sysRows.add(
        InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: widget.onOpenSys == null
              ? null
              : () async {
                  await widget.onOpenSys!(s);
                  if (mounted) setState(() {});
                },
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 5, horizontal: 2),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: w.Text(
                    '$nm${s.date != null ? ' (${s.date})' : ''}\n'
                    '${s.amount != null ? '${_fmtMoney(s.amount!)} ج.م' : 'المبلغ غير مقروء'}'
                    '${n > 1 ? ' • مجموع $n باتشات' : ''}'
                    '${s.txn != null ? '\nإيصالات إلكترونية: ${s.txn}${s.txnAll != null && s.txnAll != s.txn ? ' (إجمالي العمليات ${s.txnAll})' : ''}' : ''}',
                    style: const TextStyle(fontSize: kFsMd),
                  ),
                ),
                w.Text(
                  statusTxt,
                  style: TextStyle(
                    fontSize: kFsSm,
                    fontWeight: FontWeight.bold,
                    color: _tintFg(
                      context,
                      okMatch ? kOk : kReviewTone,
                    ),
                  ),
                ),
                if (widget.onOpenSys != null) ...[
                  const SizedBox(width: 4),
                  Icon(
                    Icons.edit_outlined,
                    size: 16,
                    color: cs.onSurfaceVariant,
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    }

    Widget stat(String label, String value, MaterialColor c) => Container(
      width: 108,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
      decoration: BoxDecoration(
        color: _tintBg(context, c, soft: true),
        border: Border.all(color: _tintBorder(context, c)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        children: [
          w.Text(
            value,
            style: TextStyle(
              fontSize: kFsLg,
              fontWeight: FontWeight.bold,
              color: _tintFg(context, c),
            ),
          ),
          const SizedBox(height: 2),
          w.Text(
            label,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: kFsXs, color: _tintFg(context, c)),
          ),
        ],
      ),
    );

    Widget box(MaterialColor c, List<Widget> kids, {bool soft = false}) =>
        Container(
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: _tintBg(context, c, soft: soft),
            border: Border.all(color: _tintBorder(context, c)),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: kids,
          ),
        );

    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          toolbarHeight: 54,
          title: w.Text(_l(context, 'تقرير التقفيل', 'Closing report')),
          actions: const [HeaderButtons()],
          bottom: TabBar(
            tabs: [
              Tab(text: _l(context, 'ملخص', 'Summary')),
              Tab(
                text:
                    '${_l(context, 'مراجعة', 'Review')} (${review.length + widget.warnings.length})',
              ),
              Tab(text: _l(context, 'مطابقة 3×1', '3-in-1')),
            ],
          ),
        ),
        body: TabBarView(
          children: [
            ListView(
              padding: const EdgeInsets.all(8),
              children: [
                // v110: تقرير آخر اليوم (إكسيل زيادة وعجز لكل وحدة)
                if (widget.onDayReport != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: FilledButton.icon(
                      onPressed: () => widget.onDayReport!(),
                      icon: const Icon(Icons.table_chart_outlined),
                      label: w.Text(
                        _l(
                          context,
                          '📊 تقرير آخر اليوم (زيادة وعجز)',
                          '📊 End-of-day report (over/short)',
                        ),
                      ),
                    ),
                  ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    stat(
                      _l(context, 'إيصالات', 'Receipts'),
                      '${counted.length}',
                      kInfo,
                    ),
                    stat(
                      _l(context, 'الإجمالي', 'Total'),
                      total.toStringAsFixed(2),
                      kOk,
                    ),
                    stat(
                      _l(context, 'ناقص', 'Missing'),
                      '${widget.missing.length}',
                      widget.missing.isNotEmpty ? kWarn : kOk,
                    ),
                    stat(
                      _l(context, 'مراجعة', 'Review'),
                      '${review.length}',
                      review.isNotEmpty ? kReviewTone : kOk,
                    ),
                    stat(
                      _l(context, 'مبالغ السيستم', 'System amounts'),
                      '${sysList.length}',
                      Colors.blueGrey,
                    ),
                    stat(
                      _l(context, 'فروق السيستم', 'System differences'),
                      '$sysDiffs',
                      sysDiffs > 0 ? kErr : kOk,
                    ),
                  ],
                ),
                if (sysList.isNotEmpty)
                  box(kInfo, [
                    w.Text(
                      '🖥️ ${_l(context, 'مبالغ السيستم', 'System amounts')} (${sysList.length})',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 4),
                    ...sysRows,
                  ], soft: true),
                if (widget.missing.isNotEmpty)
                  box(kWarn, [
                    w.Text(
                      '⚠️ ${_l(context, 'ماكينات ناقصة', 'Missing machines')} (${widget.missing.length} ${_l(context, 'من', 'of')} $kMainMachines):',
                      style: TextStyle(
                        fontWeight: FontWeight.bold,
                        color: _tintFg(context, kWarn),
                      ),
                    ),
                    const SizedBox(height: 4),
                    w.Text(
                      widget.missing
                          .map((n) {
                            final tid = numToTid[n];
                            return '$n (${tid == null ? '' : terminals[tid]?.unitName ?? ''})';
                          })
                          .join(' ، '),
                      style: const TextStyle(fontSize: kFsMd),
                    ),
                  ]),
                const SizedBox(height: 16),
              ],
            ),
            ListView(
              padding: const EdgeInsets.all(8),
              children: [
                if (widget.warnings.isNotEmpty)
                  box(kReviewTone, [
                    w.Text(
                      '${_l(context, 'ملاحظات للمراجعة', 'Notes for review')} (${widget.warnings.length}):',
                      style: const TextStyle(fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 4),
                    for (final x in widget.warnings)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 2),
                        child: w.Text(
                          '• $x',
                          style: const TextStyle(fontSize: kFsSm),
                        ),
                      ),
                  ], soft: true),
                const SizedBox(height: 10),
                w.Text(
                  '${_l(context, 'إيصالات محتاجة مراجعة', 'Receipts needing review')} (${review.length})',
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: kFsMd,
                  ),
                ),
                const SizedBox(height: 4),
                if (review.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Center(
                      child: w.Text(
                        _l(
                          context,
                          'مفيش إيصالات محتاجة مراجعة.',
                          'No receipts need review.',
                        ),
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    ),
                  ),
                for (final it in review)
                  Card(
                    margin: const EdgeInsets.symmetric(vertical: 2),
                    child: ListTile(
                      onTap: () async {
                        await widget.onOpen(it);
                        if (mounted) setState(() {});
                      },
                      leading: Icon(
                        Icons.warning_amber,
                        color: _tintBorder(context, kReviewTone),
                      ),
                      title: w.Text(
                        it.ignoredDoc || it.ign == 'drop'
                            ? 'مستند متجاهل - ${baseName(it.path)}'
                            : (it.orderNum != null
                                  ? machineLabel(it.orderNum, it.unitName)
                                  : (it.unitName ?? 'وحدة غير معروفة')),
                        style: const TextStyle(fontWeight: FontWeight.bold),
                      ),
                      subtitle: w.Text(
                        widget.subtitleOf(it),
                        style: const TextStyle(fontSize: kFsSm),
                      ),
                    ),
                  ),
                const SizedBox(height: 16),
              ],
            ),
            const _ReconcileBody(),
          ],
        ),
      ),
    );
  }
}

class MachinesPage extends StatefulWidget {
  const MachinesPage({super.key});

  @override
  State<MachinesPage> createState() => _MachinesPageState();
}

class _MachinesPageState extends State<MachinesPage>
    with WidgetsBindingObserver {
  String? pdfDir; // null = مستندات واتساب (تلقائي)
  int days = 0;
  bool skipDone = true;
  bool reviewOnly = false;
  String _q = '';
  int _sort = 0;
  final TextEditingController _searchCtl = TextEditingController();
  bool namingDone =
      false; // التسمية خلصت (حتى لو العد لسه شغال): زرار الإرسال يتفعل
  bool busy = false;
  bool stopReq = false;
  bool settingsOpen = false;
  double progressValue = 0;
  String status =
      'اضغط "فحص إيصالات الدفع" لفحص إيصالات الدفع من مستندات واتساب.';
  final List<MResult> results = [];
  AppLifecycleState _life = AppLifecycleState.resumed;
  String destDir = loadMOut();
  String _curLabel = ''; // اسم الملف اللي بيتعد دلوقتي (للتقدّم صفحة صفحة)
  bool autoScan = false;
  Timer? _autoTimer;
  String _doneSig = '';
  String _pendSig = '';

  // ───── فحص تلقائي: بيراقب ملفات PDF الجديدة ويفحصها لوحده (زي التقفيل) ─────
  String _scanSig() {
    try {
      final dirs = pdfDir != null
          ? [Directory(pdfDir!)]
          : findWhatsAppDocDirs();
      final now = DateTime.now();
      final cutoff = days < 0
          ? DateTime(2000)
          : DateTime(
              now.year,
              now.month,
              now.day,
            ).subtract(Duration(days: days));
      final have = results.map((r) => r.key).toSet();
      var n = 0, size = 0, latest = 0;
      for (final d in dirs) {
        if (d.path == destDir || d.path == defaultMDest) continue;
        for (final e in d.listSync().whereType<File>()) {
          final b = baseName(e.path);
          if (b.startsWith('.')) continue;
          final fd = fileDate(e);
          if (fd.isBefore(cutoff)) continue;
          var isPdf = b.toLowerCase().trim().endsWith('.pdf');
          if (!isPdf &&
              !b
                  .substring(b.lastIndexOf('.') + 1)
                  .contains(RegExp(r'[A-Za-z0-9]'))) {
            isPdf = _hasPdfHeader(e);
          }
          if (!isPdf || _isAppReportName(b)) continue;
          final len = e.lengthSync();
          if (skipDone && have.contains('$b:$len')) continue; // اتفحص قبل كده
          n++;
          size += len;
          final ms = fd.millisecondsSinceEpoch;
          if (ms > latest) latest = ms;
        }
      }
      return n == 0 ? '' : '$n:$size:$latest';
    } catch (_) {
      return '';
    }
  }

  Future<void> _watchService(bool on) async {
    try {
      if (on) {
        await _chan.invokeMethod('startKeepAlive', {
          'title': 'A2R POS',
          'text': 'مراقبة الإيصالات الجديدة...',
        });
      } else {
        await stopKeepAliveSafe();
      }
    } catch (_) {}
  }

  Timer? _dirBounceM;

  void _onNativeDirChangeM() {
    if (!mounted || !autoScan) return;
    _lastDirSigM = '';
    _autoTick();
    _dirBounceM?.cancel();
    _dirBounceM = Timer(const Duration(milliseconds: 1600), () {
      _lastDirSigM = '';
      _autoTick();
    });
  }

  void _startAuto() {
    _autoTimer?.cancel();
    _dirBounceM?.cancel();
    machDirChangedG = _onNativeDirChangeM;
    final dirs = pdfDir != null
        ? [pdfDir!]
        : findWhatsAppDocDirs().map((d) => d.path).toList();
    try {
      _chan.invokeMethod('watchDirs', {'tag': 'mach', 'dirs': dirs});
    } catch (_) {}
    // مؤقت احتياطي كل 15 ثانية (المراقبة اللحظية عبر FileObserver في أندرويد)
    _autoTimer = Timer.periodic(
      const Duration(seconds: 15),
      (_) => _autoTick(),
    );
    _watchService(true);
  }

  void _stopAuto() {
    _autoTimer?.cancel();
    _autoTimer = null;
    _dirBounceM?.cancel();
    _dirBounceM = null;
    machDirChangedG = null;
    try {
      _chan.invokeMethod('stopWatchDirs', {'tag': 'mach'});
    } catch (_) {}
    _watchService(homeAutoG);
  }

  String _lastDirSigM = '';
  int _idleTicksM = 0;

  String _dirSigM() {
    try {
      final dirs = pdfDir != null
          ? [Directory(pdfDir!)]
          : findWhatsAppDocDirs();
      return dirs
          .map(
            (d) => '${d.path}:${d.statSync().modified.millisecondsSinceEpoch}',
          )
          .join('|');
    } catch (_) {
      return '';
    }
  }

  Future<void> _autoTick() async {
    if (!mounted ||
        !autoScan ||
        busy ||
        chainRunning ||
        homeBusyG ||
        quickBusyG)
      return;
    final ds = _dirSigM();
    if (ds.isNotEmpty &&
        ds == _lastDirSigM &&
        _pendSig.isEmpty &&
        ++_idleTicksM < 15)
      return;
    _idleTicksM = 0;
    _lastDirSigM = ds;
    final sig = _scanSig();
    if (sig.isEmpty || sig == _doneSig) {
      _pendSig = '';
      return;
    }
    if (sig != _pendSig) {
      _pendSig = sig; // لسه الملفات بتنزل: نستنى الدورة الجاية
      return;
    }
    _pendSig = '';
    await _liteCount();
  }

  Future<void> _setAuto(bool v) async {
    machAutoG = v;
    setState(() => autoScan = v);
    final cfg = _readCfg();
    cfg['autoScanM'] = v;
    _writeCfg(cfg);
    if (v) {
      await ensureNotifPerm(context);
      try {
        final st = await Permission.manageExternalStorage.status;
        if (!st.isGranted) await Permission.manageExternalStorage.request();
      } catch (_) {}
      await askBatteryExempt();
      if (!mounted || !autoScan) return;
      _doneSig =
          _scanSig(); // الملفات الموجودة دلوقتي مش هتتفحص تلقائي، الجديد بس
      _pendSig = '';
      _startAuto();
      setState(
        () => status = 'الفحص التلقائي الخفيف شغال: أي PDF جديد هيتعدّ لوحده وهيجيلك إشعار بالنتيجة.',
      );
    } else {
      _stopAuto();
    }
  }

  // ───── الفحص الخفيف: بيعدّ الملفات الجديدة بس (تسمية + عدّ) ويبعتلك إشعار، من غير ما يلمس القديم ───────
  List<MResult> _liteNew = <MResult>[];

  Future<void> _liteCount() async {
    if (quickBusyG || busy) return;
    quickBusyG = true;
    _liteNew = <MResult>[];
    _doneSig = _scanSig();
    try {
      await start(count: true, lite: true);
    } catch (e) {
      _dbg('LITE_M_FAIL $e');
    } finally {
      quickBusyG = false;
    }
    if (!mounted || !autoScan) return;
    final lines = <String>[];
    String? openKey;
    var openBad = false;
    for (final r in _liteNew) {
      final l = _liteLine(r);
      if (l != null) {
        lines.add(l);
        final isBad = l.startsWith('⚠️');
        if (openKey == null || (isBad && !openBad)) {
          openKey = r.key;
          openBad = isBad;
        }
      }
    }
    if (lines.isNotEmpty) await _liteNotify(lines, openKey: openKey);
  }

  String? _liteLine(MResult r) {
    if (r.excluded) return null;
    final nm = r.newName ?? r.pdfName;
    final why = <String>[];
    if (r.pending) why.add('لسه ما اتعدّش');
    // تنبيه «نفس الماكينة اتعرفت كمان في ملف تاني» ملغي (أحمد 2026-12-14):
    // العلامة بتفضل جوه التطبيق للمراجعة، بس ما بتطلعش في الإشعار أبداً.
    final notes = r.notes
        .where(
          (n) =>
              !n.startsWith('نفس الماكينة') &&
              !n.startsWith('الـ PDF اتعرّف على نفس ماكينة ملف تاني'),
        )
        .toList();
    if (!r.ok) why.addAll(notes.take(2));
    final d = _batchDiff(r);
    if (d != null && d != 0) {
      why.add(
        d > 0
            ? 'ناقص $d عن عدد معاملات الباتش'
            : 'زيادة ${-d} عن عدد معاملات الباتش',
      );
    }
    if (r.softWarn && why.isEmpty) why.add('فرق بسيط عن المتوقع - راجعه');
    // لو السبب الوحيد لعدم السلامة هو علامة نفس الماكينة الملغية من الإشعار،
    // السطر يطلع سليم ✅ من غير «محتاج مراجعة».
    if (!r.ok && why.isEmpty && (r.seqBad || notes.isNotEmpty || !r.cntOk))
      why.add(r.seqBad ? 'العدد مختلف عن تسلسل الإيصالات' : 'محتاج مراجعة');
    final cnt = r.count >= 0 ? '${r.count} إيصال' : '';
    if (why.isEmpty) return '✅ $nm: $cnt';
    return '⚠️ $nm${cnt.isEmpty ? '' : ' ($cnt)'}: ${why.join('، ')}';
  }

  Future<void> _liteNotify(List<String> lines, {String? openKey}) async {
    final text = lines.join('\n');
    final bad = lines.any((l) => l.startsWith('⚠️'));
    // داخل التطبيق: SnackBar لو التطبيق ظاهر، وإشعار التليفون دايماً (ظاهر أو لأ)
    if (mounted && _life == AppLifecycleState.resumed) {
      try {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: w.Text(tr(text)),
            duration: Duration(seconds: bad ? 8 : 4),
          ),
        );
      } catch (_) {}
    }
    await postAutoNotify(
      tab: 'mach',
      title:
          '${bad ? '⚠️' : '✅'} A2R POS - فحص إيصالات الدفع${lines.length > 1 ? ' (${lines.length} ملفات)' : ''}',
      text: text,
      bad: bad,
      openKey: openKey,
    );
  }

  // نفس زرار "فحص إيصالات الدفع": تسمية + عدّ كل الإيصالات (والتلقائي بيفحص الجديد بس)
  List<MResult> _visibleResults() {
    var l = results.where((r) => !reviewOnly || !r.ok).toList();
    final q = _q.trim().toLowerCase();
    if (q.isNotEmpty) {
      l = l
          .where(
            (r) => [
              r.newName ?? '',
              r.pdfName,
              '${r.orderNum ?? ''}',
            ].any((t) => t.toLowerCase().contains(q)),
          )
          .toList();
    }
    switch (_sort) {
      case 1:
        _stableSort<MResult>(
          l,
          (a, b) => (a.orderNum ?? 999).compareTo(b.orderNum ?? 999),
        );
        break;
      case 2:
        _stableSort<MResult>(
          l,
          (a, b) => (_batchDiff(b)?.abs() ?? -1).compareTo(
            _batchDiff(a)?.abs() ?? -1,
          ),
        );
        break;
      case 3:
        _stableSort<MResult>(l, (a, b) => b.count.compareTo(a.count));
        break;
    }
    return l;
  }

  Future<void> _startCountAll({bool auto = false}) async {
    _doneSig = _scanSig();
    if (!auto) {
      for (final r in results) {
        if (r.count <= 0 && r.verdict == 0) {
          r.count = -1;
          r.tries = 0; // من غير ده الملف اللي فشل قبل كده بيتخطّى على طول
          r.cntNotes.clear();
        }
      }
    }
    await start(count: true);
  }

  // ملخص العد (نفس رسالة "اكتمل العد")
  String _countLine() {
    final pend = results.where((r) => r.pending).length;
    final total = results.fold<int>(
      0,
      (a, r) => a + (r.count > 0 && !r.excluded ? r.count : 0),
    );
    final named = results.where((r) => r.newName != null && !r.excluded).length;
    return '${results.length} ملف، $named اتسمّى، إجمالي $total إيصال${pend > 0 ? ' (فاضل $pend لسه)' : ''}';
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    pdfDir = loadPdfDir();
    // v97: الفحص التلقائي بيفضل على آخر حالة انت سبته عليها، وما بيتقفلش غير بإيدك
    final cfgM = _readCfg();
    autoScan = cfgM['autoScanM'] == true;
    machAutoG = autoScan;
    machRunG = () => _startCountAll();
    machSumG = _countLine;
    openReqG.addListener(_onOpenReqM);
    days = sharedDays.value;
    sharedDays.addListener(_syncDays);
    wipeSignal.addListener(_onWipe);
    settingsResetSignal.addListener(_onSettingsReset);
    closingTxn.addListener(_onClosing);
    results.addAll(loadMState());
    results.sort(_cmpM);
    final pend = results.where((r) => r.pending).length;
    if (results.isNotEmpty) {
      status = pend > 0
          ? 'فيه $pend ملف لسه ما اتعدّش. اضغط \"فحص إيصالات الدفع\" لما تحب.'
          : 'آخر نتيجة: ${results.length} ملف.';
    }
    if (autoScan) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _resumeAuto());
    }
  }

  // v97: رجوع الفحص التلقائي بعد فتح التطبيق (نفس اللي بيحصل لما تفعّله، من غير ما نسأل عن أذونات تاني)
  Future<void> _resumeAuto() async {
    if (!mounted || !autoScan) return;
    final miss = await autoPermMissing();
    if (!mounted || !autoScan) return;
    _doneSig = _scanSig(); // زي التفعيل بالظبط: الجديد بس هو اللي يتعدّ تلقائي
    _pendSig = '';
    _startAuto();
    if (miss.isNotEmpty) {
      setState(
        () => status =
            '⚠️ الفحص التلقائي لسه مفعّل، بس ناقصه: ${miss.join(' و ')}. افتحه من إعدادات التليفون علشان يشتغل صح.',
      );
    }
  }

  @override
  void dispose() {
    _autoTimer?.cancel();
    _dirBounceM?.cancel();
    machDirChangedG = null;
    try {
      _chan.invokeMethod('stopWatchDirs', {'tag': 'mach'});
    } catch (_) {}
    machRunG = null;
    machSumG = null;
    machAutoG = false;
    openReqG.removeListener(_onOpenReqM);
    sharedDays.removeListener(_syncDays);
    wipeSignal.removeListener(_onWipe);
    settingsResetSignal.removeListener(_onSettingsReset);
    closingTxn.removeListener(_onClosing);
    WidgetsBinding.instance.removeObserver(this);
    for (final r in results) {
      r.ctl.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _life = state;
    if (busy) _dbg('LIFECYCLE $state');
  }

  void _syncDays() {
    if (!mounted || busy || days == sharedDays.value) return;
    setState(() => days = sharedDays.value);
  }

  // "رجّع كل الإعدادات للافتراضي": الفولدرات والفترة والفحص التلقائي
  void _onSettingsReset() {
    if (!mounted) return;
    if (autoScan) _setAuto(false);
    setState(() {
      pdfDir = null;
      destDir = defaultMDest;
      days = 0;
    });
  }

  void _onWipe() {
    if (!mounted) return;
    for (final r in results) {
      r.ctl.dispose();
    }
    setState(() {
      results.clear();
      progressValue = 0;
      namingDone = false;
      reviewOnly = false;
      status = 'تم مسح كل حاجة. اضغط "فحص إيصالات الدفع" لبدء يوم جديد.';
    });
  }

  void _onClosing() {
    if (mounted) setState(() {});
  }

  void _onOpenReqM() {
    final key = openKeyOf(openReqG.value, 'mach|');
    if (key != null) _openByKeyM(key, 0);
  }

  Future<void> _openByKeyM(String key, int tries) async {
    if (!mounted) return;
    MResult? it;
    for (final r in results) {
      if (r.key == key) {
        it = r;
        break;
      }
    }
    if (it == null || busy) {
      if (tries < 15) {
        await Future.delayed(const Duration(milliseconds: 600));
        return _openByKeyM(key, tries + 1);
      }
      return;
    }
    await openPdf(it.openPath);
  }

  Future<void> openPdf(String? path) async {
    if (path == null || !File(path).existsSync()) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('الملف مش موجود.')));
      return;
    }
    try {
      final ok = await _chan.invokeMethod<bool>('openFile', {
        'path': path,
        'mime': 'application/pdf',
      });
      if (ok == true) return;
    } catch (_) {}
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('مفيش برنامج يفتح الـ PDF.')));
  }

  Future<void> pickDir() async {
    final perm = await Permission.manageExternalStorage.request();
    if (!perm.isGranted) {
      setState(() => status = 'لازم تسمح بالوصول لكل الملفات الأول.');
      return;
    }
    if (!mounted) return;
    final res = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => FolderPicker(start: pdfDir ?? root)),
    );
    if (res != null) {
      savePdfDir(res);
      setState(() => pdfDir = res);
    }
  }

  Future<void> pickManualPdfs() async {
    try {
      final paths = await pickFilesViaChooser(
        context,
        mime: 'application/pdf',
        title: 'اختر تطبيق الملفات',
        prefKey: 'defPdf',
      );
      if (paths == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: w.Text(
                'منتقي الملفات مش متاح في النسخة دي (الجزء الـ native ناقص).',
              ),
            ),
          );
        }
        return;
      }
      if (paths.isNotEmpty) await start(manualPaths: paths);
    } catch (e) {
      _dbg('pickManualPdfs error: $e');
    }
  }

  Future<void> pickOut() async {
    final perm = await Permission.manageExternalStorage.request();
    if (!perm.isGranted) {
      setState(() => status = 'لازم تسمح بالوصول لكل الملفات الأول.');
      return;
    }
    if (!mounted) return;
    final res = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => FolderPicker(start: destDir)),
    );
    if (res != null) {
      try {
        final t = File('$res/.write_test')..writeAsStringSync('x');
        t.deleteSync();
      } catch (_) {
        setState(() => status = 'مش قادر أكتب في الفولدر ده: $res');
        return;
      }
      saveMOut(res);
      setState(() => destDir = res);
    }
  }

  void useDefaultOut() {
    saveMOut(null);
    setState(() => destDir = defaultMDest);
  }

  Future<void> openDest() async {
    try {
      Directory(destDir).createSync(recursive: true);
    } catch (_) {}
    try {
      if (await chooseAndOpenFolder(context, destDir)) return;
    } catch (_) {}
    await Clipboard.setData(ClipboardData(text: destDir));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('مقدرتش أفتح الفولدر. المسار اتنسخ: $destDir')),
    );
  }

  // مسار الملف الفعلي للنقل: الملف المسمّى لو موجود، وإلا الأصلي (ملفات فيها مشكلة وما اتسمّتش)
  String? _transferPathOf(MResult r) {
    final op = r.openPath;
    if (op != null && File(op).existsSync()) return op;
    if (r.srcPath.isNotEmpty && File(r.srcPath).existsSync()) return r.srcPath;
    return null;
  }

  // نقل كل ملفات الدفع (حتى اللي فيها مشكلة أو لسه متسمّتش) ما عدا المستبعد، لفولدر بتاريخ اليوم
  Future<void> transferGood() async {
    final items = <MResult, String>{};
    for (final r in results) {
      if (r.excluded) continue;
      final p = _transferPathOf(r);
      if (p != null) items[r] = p;
    }
    // النسخ متاح بعد التسمية (حتى لو العد شغال)، والنقل بس بعد ما العد يخلص
    final countDone = !busy && !results.any((r) => !r.excluded && r.pending);
    final moved = await transferFilesViaPicker(
      context,
      items.values.toSet().toList(),
      allowMove: countDone,
    );
    if (moved == null || moved.isEmpty || !mounted) return;
    items.forEach((r, p) {
      final np = moved[p];
      if (np == null) return;
      if (File(p).existsSync())
        return; // نسخ: الأصل لسه موجود فالمسارات ما تتغيرش
      if (r.srcPath == p) r.srcPath = np;
      r.openPath = np;
    });
    saveMState(results);
    setState(() {});
  }

  // ───── المشاركة: كل الملفات مرة واحدة، أو ملف ملف ─────
  Future<void> shareAll() async {
    final files = results
        .where(
          (r) =>
              !r.excluded &&
              r.newName != null &&
              r.openPath != null &&
              File(r.openPath!).existsSync(),
        )
        .map((r) => XFile(r.openPath!, mimeType: 'application/pdf'))
        .toList();
    if (files.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('مفيش ملفات مسمّاة لمشاركتها.')),
      );
      return;
    }
    if (!await confirmSend(
      context,
      review: results.where((r) => !r.ok).length,
      missing: missingMachines().length,
      pending: results.where((r) => r.pending).length,
    )) {
      return;
    }
    await Share.shareXFiles(files, text: 'إيصالات الدفع (${files.length} ملف)');
  }

  // صح = يفضل مع ملفات اليوم، غلط = يتشال من الإرسال والعد والفولدر. الضغط تاني بيلغي الاختيار
  void setVerdict(MResult r, int v, {bool toggle = true}) {
    final nv = (toggle && r.verdict == v) ? 0 : v;
    final wasExcluded = r.excluded;
    r.verdict = nv;
    final op = r.openPath;
    try {
      if (nv < 0 && !wasExcluded) {
        // مسح النسخة المتسمية بس (مش الأصلي أبداً)
        if (op != null && op != r.srcPath && op.startsWith(destDir))
          File(op).deleteSync();
      } else if (nv >= 0 && wasExcluded && r.newName != null) {
        final src = File(r.srcPath);
        if (op != null && op != r.srcPath && src.existsSync()) {
          if (File(op).existsSync()) {
            r.openPath = r.srcPath; // فيه ملف تاني واخد الاسم ده
          } else {
            Directory(File(op).parent.path).createSync(recursive: true);
            src.copySync(op);
          }
        }
      }
    } catch (_) {}
    saveMState(results);
    setState(() {});
    // علّمته صح بس التطبيق مش عارف ماكينته: اسأل عليها وسمّيه وعدّه
    if (nv > 0 && r.newName == null && r.tidUsed == null && !busy)
      assignMachine(r);
  }

  // تحديد الماكينة بإيدك لملف مش معروف: بيتسمّى وبيتعدّ وبيدخل في إيصالات اليوم
  Future<void> assignMachine(MResult r) async {
    if (busy) return;
    int? guess = r.orderNum;
    guess ??= int.tryParse(
      RegExp(r'^\s*(\d{1,2})').firstMatch(r.pdfName)?.group(1) ?? '',
    );
    if (guess != null && (guess < 1 || guess > machineCount)) guess = null;
    int? sel = guess;
    final picked = await showDialog<int>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          title: const Text('ده إيصال أنهي ماكينة؟'),
          content: DropdownButton<int>(
            isExpanded: true,
            value: sel,
            hint: const Text('اختار الماكينة'),
            items: [
              for (var i = 1; i <= machineCount; i++)
                DropdownMenuItem(
                  value: i,
                  child: Text(
                    'ماكينة $i - ${terminals[numToTid[i]]?.unitName ?? ''}${terminals[numToTid[i]]?.spare == true ? ' (احتياطي)' : ''}',
                  ),
                ),
            ],
            onChanged: (v) => setS(() => sel = v),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: sel == null ? null : () => Navigator.pop(ctx, sel),
              child: const Text('تمام'),
            ),
          ],
        ),
      ),
    );
    if (picked == null) return;
    final tid = numToTid[picked];
    String? day = r.dayUsed, month = r.monthUsed;
    if (day == null || month == null) {
      // التاريخ من اسم الملف (آخر شكل 7.11)، وإلا تاريخ النهاردة
      final ms = RegExp(r'(\d{1,2})\.(\d{1,2})').allMatches(r.pdfName).toList();
      for (final m in ms.reversed) {
        final d = int.parse(m.group(1)!), mo = int.parse(m.group(2)!);
        if (d >= 1 && d <= 31 && mo >= 1 && mo <= 12) {
          day = '$d';
          month = '$mo';
          break;
        }
      }
      day ??= '${DateTime.now().day}';
      month ??= '${DateTime.now().month}';
    }
    final srcF = File(r.srcPath).existsSync()
        ? File(r.srcPath)
        : File(r.openPath ?? r.srcPath);
    try {
      await _applyName(r, srcF, tid, day, month);
    } catch (e) {
      r.idOk = false;
      r.idNotes.add('فشل التسمية: ${e.toString().split('\n').first}');
    }
    r.verdict = 1;
    r.cntNotes.clear();
    r.count = -1; // يتعدّ من جديد
    r.tries = 0;
    r.detail = '';
    saveMState(results);
    if (!mounted) return;
    setState(
      () => status =
          'اتسمّى ماكينة $picked. اضغط \"فحص إيصالات الدفع\" لعدّ إيصالاته.',
    );
  }

  Future<void> markRestOk() async {
    final list = results.where((r) => !r.ok).toList();
    if (list.isEmpty) return;
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('الباقي صح'),
        content: Text('هتعلّم ${list.length} ملف على إنهم صح؟'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('لا'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('تمام'),
          ),
        ],
      ),
    );
    if (yes != true) return;
    for (final r in list) {
      r.verdict = 1;
    }
    saveMState(results);
    if (mounted) setState(() {});
  }

  Future<void> shareOne(MResult r) async {
    final p = r.openPath;
    if (p == null || !File(p).existsSync()) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('الملف مش موجود.')));
      return;
    }
    await Share.shareXFiles([
      XFile(p, mimeType: 'application/pdf'),
    ], text: r.newName ?? r.pdfName);
  }

  Future<void> clearAll() async {
    if (results.isEmpty) {
      setState(() => status = 'مفيش حاجة للمسح.');
      return;
    }
    final mine = results
        .where((r) => r.newName != null && r.openPath != null)
        .toList();
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('مسح الكل'),
        content: Text(
          'هيتمسح ${mine.length} ملف مسمّى من:\n$destDir\n\n'
          'وهتتمسح نتيجة الفحص. (ملفات واتساب الأصلية مش هتتمس)',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('مسح'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    var n = 0;
    for (final r in mine) {
      try {
        if (r.openPath!.startsWith(destDir) ||
            r.openPath!.startsWith(defaultMDest)) {
          File(r.openPath!).deleteSync();
          n++;
        }
      } catch (_) {}
    }
    for (final r in results) {
      r.ctl.dispose();
    }
    results.clear();
    saveMState(results);
    setState(() => status = 'تم مسح $n ملف ونتيجة الفحص.');
  }

  // ───── التشغيل ─────
  // lite = الفحص الخفيف: من غير أذونات ولا إبقاء الشاشة شغالة ولا تغيير نص الخدمة، ومبيعدّش غير الملفات الجديدة
  Future<void> start({
    bool resumeOnly = false,
    bool count = false,
    List<String>? manualPaths,
    bool lite = false,
  }) async {
    if (busy) return;
    if (!lite) await waitQuickIdle(); // لو الفحص الخفيف شغال نستناه يخلص
    final granted = lite
        ? await Permission.manageExternalStorage.isGranted
        : (await Permission.manageExternalStorage.request()).isGranted;
    if (!granted) {
      if (!lite)
        setState(() => status = 'لازم تسمح بالوصول لكل الملفات الأول.');
      return;
    }
    if (!lite) {
      try {
        await Permission.notification.request();
      } catch (_) {}
      try {
        await _chan.invokeMethod('startKeepAlive', {
          'title': 'A2R POS',
          'text': 'جاري فحص إيصالات الدفع...',
        });
      } catch (_) {}
      try {
        await _chan.invokeMethod('keepScreenOn', {'on': true});
      } catch (_) {}
    }
    final sw = Stopwatch()..start();
    final logKind = chainRunning ? 'chain' : 'manual';
    if (!lite) {
      logScan(
        tab: 'mach',
        title: '▶ بدأ فحص إيصالات الدفع',
        text: manualPaths != null
            ? 'ملفات محددة يدوياً (${manualPaths.length})'
            : (chainRunning ? 'ضمن الفحص الشامل' : ''),
        kind: logKind,
      );
    }
    try {
      await _run(resumeOnly, count, manualPaths: manualPaths, lite: lite);
    } finally {
      sw.stop();
      if (!lite) {
        try {
          final first = status.split('\n').first;
          if (status.startsWith('اتوقف')) {
            logScan(
              tab: 'mach',
              title: '⏹ اتوقف فحص إيصالات الدفع',
              text: '$first\n⏱ ${fmtElapsed(sw.elapsed)}',
              kind: logKind,
            );
          } else {
            final failedRun = first.startsWith('حصل خطأ');
            logScan(
              tab: 'mach',
              title: '${failedRun ? '⚠️' : '✅'} انتهى فحص إيصالات الدفع',
              text: '$first\n⏱ ${fmtElapsed(sw.elapsed)}',
              bad: failedRun,
              kind: logKind,
            );
          }
        } catch (_) {}
      }

      if (autoScan) {
        await _watchService(true); // نفضل شغالين نراقب الملفات الجديدة
      } else if (!chainRunning) {
        await stopKeepAliveSafe(); // ما نقفلش الخدمة لو تاب التقفيل فيه فحص تلقائي
      }
      if (!lite && !chainRunning) {
        try {
          await _chan.invokeMethod('keepScreenOn', {'on': false});
        } catch (_) {}
      }
      if (mounted && _isFinalScanStatus(status)) {
        setState(
          () => status = '$status\n⏱ الوقت المستغرق: ${fmtElapsed(sw.elapsed)}',
        );
      }
      if (!lite && !chainRunning) {
        final total = results.fold<int>(
          0,
          (a, r) => a + (r.count > 0 && !r.excluded ? r.count : 0),
        );
        try {
          await _chan.invokeMethod('notify', {
            'title': tr('A2R POS - انتهى فحص إيصالات الدفع'),
            'text': tr(
              '${results.length} ملف، $total إيصال • ⏱ ${fmtElapsed(sw.elapsed)}',
            ),
          });
        } catch (_) {}
      }
    }
  }

  Future<void> _run(
    bool resumeOnly,
    bool count, {
    List<String>? manualPaths,
    bool lite = false,
  }) async {
    await prepareDefaultFiles();
    setState(() {
      busy = true;
      stopReq = false;
      progressValue = 0;
      status = 'جاري البحث عن ملفات PDF...';
    });
    try {
      Directory(destDir).createSync(recursive: true);
      Directory(mTmpDir).createSync(recursive: true);
    } catch (_) {}

    var rec = TextRecognizer(script: TextRecognitionScript.latin);
    var recClosed = false;
    Future<void> closeRec() async {
      if (recClosed) return;
      recClosed = true;
      try {
        await rec.close();
      } catch (_) {}
    }

    String? idle;
    String? crashed;
    try {
      // المرحلة 1 (سريعة): تعريف الوحدة وتسمية كل الملفات
      try {
        final lf = File('$baseDir/id_debug.txt');
        if (!resumeOnly && lf.existsSync() && lf.lengthSync() > 300000)
          lf.deleteSync();
      } catch (_) {}
      _dbg('PHASE1 start resumeOnly=$resumeOnly');
      namingDone = resumeOnly;
      final beforeKeys = results.map((r) => r.key).toSet();
      if (!resumeOnly) idle = await _identifyAll(rec, manualPaths: manualPaths);
      if (lite)
        _liteNew = results.where((r) => !beforeKeys.contains(r.key)).toList();
      _dbg('PHASE1 done');
      if (mounted) setState(() => namingDone = true);

      await closeRec();

      // المرحلة 2 (بطيئة): عدّ الإيصالات جوه كل ملف
      if (count) {
        _dbg('PHASE2 start');
        rec = TextRecognizer(script: TextRecognitionScript.latin);
        recClosed = false;
        await _countAll(rec, only: lite ? _liteNew.toSet() : null);
        _dbg('PHASE2 done');
      }
      _flagDuplicates();
    } catch (e, st) {
      // أي خطأ غير متوقع: نسجّله ونفك حالة "busy" علشان الزرار ما يفضلش واقف
      crashed = e.toString().split('\n').first;
      _dbg('RUN_ERROR $e\n$st');
    } finally {
      await closeRec();
      _curLabel = '';
      _ocrCache.clear();
      try {
        Directory(mTmpDir).deleteSync(recursive: true);
      } catch (_) {}
    }
    results.sort(_cmpM);
    saveMState(results);
    final pend = results.where((r) => r.pending).length;
    final total = results.fold<int>(
      0,
      (a, r) => a + (r.count > 0 && !r.excluded ? r.count : 0),
    );
    final named = results.where((r) => r.newName != null && !r.excluded).length;
    if (!mounted) {
      busy = false;
      return;
    }
    setState(() {
      busy = false;
      progressValue = 0;
      if (crashed != null) {
        status =
            'حصل خطأ أثناء الفحص ($crashed). اتحفظ اللي خلص، اضغط \"فحص إيصالات الدفع\" وهيكمّل من مكانه.';
      } else if (stopReq) {
        status =
            'اتوقف. فاضل $pend ملف لسه ما اتعدّش، اضغط "فحص إيصالات الدفع" وهيكمّل من مكانه.';
      } else if (results.isEmpty && idle != null) {
        status = idle;
      } else if (!count) {
        status =
            'تمت التسمية: ${results.length} ملف، $named اتسمّى واتنسخ.'
            '${pend > 0 ? ' اضغط \"فحص إيصالات الدفع\" لعدّ إيصالات $pend ملف.' : ''}';
      } else {
        status =
            'اكتمل العد: ${results.length} ملف، $named اتسمّى، إجمالي $total إيصال.'
            '${pend > 0 ? ' (فاضل $pend لسه)' : ''}';
      }
    });
  }

  DateTime? _oldCutoff; // v105: أول يوم في الفترة (null = كل الأيام)
  Set<String> _manualPicked = {}; // v105: ملفات اخترتها بإيدك: مبتتشالش لو قديمة

  // بيرجّع رسالة لو مفيش حاجة جديدة يفحصها
  Future<String?> _identifyAll(
    TextRecognizer rec, {
    List<String>? manualPaths,
  }) async {
    final dirs = pdfDir != null ? [Directory(pdfDir!)] : findWhatsAppDocDirs();
    if (manualPaths != null) dirs.clear();
    final now = DateTime.now();
    final cutoff = days < 0
        ? DateTime(2000)
        : DateTime(now.year, now.month, now.day).subtract(Duration(days: days));
    final have = results.map((r) => r.key).toSet();
    _oldCutoff = days < 0 ? null : cutoff;
    _manualPicked = {...?manualPaths};
    _dbg('DIRS: ${dirs.map((d) => d.path).join(' | ')}');
    final pdfs = <File>[];
    var skipped = 0;
    for (final d in dirs) {
      if (d.path == destDir || d.path == defaultMDest)
        continue; // ناتج التطبيق نفسه
      try {
        for (final e in d.listSync().whereType<File>()) {
          final n = baseName(e.path);
          final fd = fileDate(e);
          var isPdf = n.toLowerCase().trim().endsWith('.pdf');
          if (!isPdf &&
              !fd.isBefore(cutoff) &&
              !n
                  .substring(n.lastIndexOf('.') + 1)
                  .contains(RegExp(r'[A-Za-z0-9]'))) {
            isPdf = _hasPdfHeader(e); // ملفات واتساب DOC-... من غير امتداد
          }
          if (!isPdf) {
            if (!fd.isBefore(cutoff))
              _dbg('SKIP(مش PDF) $n  size=${e.lengthSync()}');
            continue;
          }
          // إخراج التقفيل بتاع التطبيق بس (الاسكندريه 5.11.pdf)، أي اسم تاني بيتفحص عادي
          if (_isAppReportName(n)) {
            _dbg('SKIP(تقرير التطبيق) $n');
            continue;
          }
          if (fd.isBefore(cutoff)) {
            if (fd.isAfter(cutoff.subtract(const Duration(days: 14)))) {
              _dbg('SKIP(أقدم من الفترة: $fd) $n');
            }
            continue;
          }
          if (have.contains('$n:${e.lengthSync()}') && skipDone) {
            skipped++;
            _dbg('SKIP(اتفحص قبل كده) $n');
            continue;
          }
          pdfs.add(e);
        }
      } catch (_) {}
    }
    pdfs.sort((a, b) => baseName(a.path).compareTo(baseName(b.path)));
    if (manualPaths != null) pdfs.addAll(manualPaths.map((p) => File(p)));
    if (pdfs.isEmpty) {
      if (dirs.isEmpty)
        return 'مش لاقي فولدر مستندات واتساب. اختار فولدر بإيدك.';
      return skipped > 0
          ? 'كل الملفات في الفترة دي اتفحصت قبل كده ($skipped ملف).'
          : 'مفيش ملفات PDF في الفترة دي.';
    }
    // امسح كل النتايج/النسخ القديمة للملفات اللي هنفحصها دلوقتي *قبل* التسمية،
    // علشان أسماء قديمة متعملش تضارب وتطلّع "_2" من غير ما يكون فيه ملف مكرر.
    for (final pf in pdfs) {
      final pn = baseName(pf.path);
      final ps = pf.lengthSync();
      for (final o
          in results
              .where((x) => x.key == '$pn:$ps' || x.srcPath == pf.path)
              .toList()) {
        try {
          if (o.newName != null &&
              o.openPath != null &&
              o.openPath != o.srcPath) {
            File(o.openPath!).deleteSync();
          }
        } catch (_) {}
        o.ctl.dispose();
        results.remove(o);
      }
    }
    for (var i = 0; i < pdfs.length; i++) {
      if (stopReq) break;
      final f = pdfs[i];
      final name = baseName(f.path);
      final size = f.lengthSync();
      // لو الملف ده اتفحص قبل كده وإحنا بنعيد: امسح الإدخال القديم ونسخته
      for (final o in results.where((x) => x.key == '$name:$size').toList()) {
        try {
          if (o.newName != null && o.openPath != null)
            File(o.openPath!).deleteSync();
        } catch (_) {}
        o.ctl.dispose();
        results.remove(o);
      }
      final r = MResult(name)
        ..srcPath = f.path
        ..size = size;
      setState(() => status = 'تعريف الملفات ${i + 1} / ${pdfs.length}: $name');
      try {
        await _identifyOne(r, f, rec);
      } on ScanStopped {
        r.ctl.dispose();
        break; // الملف ده ما اتسجلش: هيتعرّف تاني في الفحص الجاي
      } catch (e, st) {
        r.idOk = false;
        r.idNotes.add('فشل التعريف: ${e.toString().split('\n').first}');
        final ss = st.toString();
        _dbg(
          'ERROR(تعريف) $name size=$size: $e\n${ss.substring(0, ss.length > 600 ? 600 : ss.length)}',
        );
      }
      r.openPath ??= f.path;
      results.add(r);
      saveMState(results);
      _dbg(
        'FILE ${i + 1}/${pdfs.length} done: $name  RSS=${ProcessInfo.currentRss ~/ 1048576}MB',
      );
      if (!mounted) return null;
      setState(() => progressValue = (i + 1) / pdfs.length);
    }
    _dbg('resolveDuplicates start');
    await _resolveDuplicates();
    _flagDuplicates();
    results.sort(_cmpM);
    saveMState(results);
    _dbg('resolveDuplicates done');
    return null;
  }

  // قراءة صفحات الـ PDF (لحد 6) وتصويت على Terminal ID، وبعدين مطابقتها باسم الملف الأصلي
  // ⚡ تعريف سريع من صور الصفحات (JPEG) جوه الـ PDF مباشرة: نفس الصور اللي العد السريع بيقراها، من غير تحويل.
  // بيتقبل بس لو النتيجة قوية بنفس شرط الوقوف البدري بتاع الطريقة القديمة (Terminal ID واضح + يوم معقول)،
  // غير كده بنرجع للطريقة القديمة (تحويل الصفحات) من الأول. القراءات بتتحفظ علشان العد ما يعيدهاش.
  Future<(StringBuffer, Map<String, double>, MIdent)?> _identifyFromJpeg(
    MResult r,
    Uint8List bytes,
    TextRecognizer rec,
  ) async {
    final A2RPdfPagePlan plan;
    try {
      plan = await _pdfPagePlanAsync(bytes);
    } catch (_) {
      return null;
    }
    if (plan.pages.isEmpty) return null;
    final sb = StringBuffer();
    final votes = <String, double>{};
    var id = MIdent();
    for (var pi = 0; pi < plan.pages.length && pi < 25; pi++) {
      if (stopReq) throw const ScanStopped();
      if (pi >= 6 && votes.isNotEmpty) break;
      final rg = plan.pages[pi];
      if (rg == null) continue;
      try {
        final res = await _ocrJpegPage(rec, bytes, rg, 'idj_$pi', keep: true);
        sb.writeln(res.text);
        _tidVotes(res.text).forEach((k, v) => votes[k] = (votes[k] ?? 0) + v);
      } catch (_) {
        continue;
      }
      id = _identify(sb.toString());
      final rk = _rankVotes(votes);
      if (id.day != null &&
          _plausibleDay(id.day, id.month) &&
          rk.isNotEmpty &&
          rk.first.value >= 3 &&
          (rk.length < 2 || rk.first.value >= rk[1].value * 2)) {
        _dbg('ID_JPEG ${r.pdfName}: ${pi + 1} صفحة');
        return (sb, votes, id);
      }
    }
    _dbg('ID_JPEG ${r.pdfName}: مش واضح، هنحوّل الصفحات (الطريقة القديمة)');
    return null;
  }

  Future<void> _identifyOne(MResult r, File f, TextRecognizer rec) async {
    final bytes = await f.readAsBytes();
    var sb = StringBuffer();
    var votes = <String, double>{};
    var id = MIdent();
    final fast = await _identifyFromJpeg(r, bytes, rec);
    if (fast != null) {
      sb = fast.$1;
      votes = fast.$2;
      id = fast.$3;
    }
    for (var pi = 0; fast == null && pi < 25; pi++) {
      if (stopReq) throw const ScanStopped();
      // بعد 6 صفحات لو لقينا ماكينة نوقف، ولو لسه مفيش نكمّل لحد 25 صفحة
      if (pi >= 6 && votes.isNotEmpty) break;
      var got = false;
      try {
        final dpi = await _safeDpi(bytes, pi, 200);
        await for (final page in Printing.raster(
          bytes,
          pages: [pi],
          dpi: dpi,
        )) {
          got = true;
          final png = await page.toPng();
          final tp = File('$mTmpDir/id_$pi.png');
          _ensureMTmp();
          await tp.writeAsBytes(png);
          try {
            final res = await _ocr(rec, tp.path);
            sb.writeln(res.text);
            _tidVotes(res.text)
                .forEach((k, v) => votes[k] = (votes[k] ?? 0) + v);
          } catch (_) {}
          try {
            tp.deleteSync();
          } catch (_) {}
        }
      } catch (e) {
        if (!_pageEnd(e) || pi == 0) rethrow; // آخر صفحة عدّت = مش خطأ
      }
      if (!got) break;
      id = _identify(sb.toString());
      final rk = _rankVotes(votes);
      // وقف بدري لو الماكينة واضحة (Terminal ID مقروء بوضوح) واليوم معروف
      if (id.day != null &&
          rk.isNotEmpty &&
          rk.first.value >= 3 &&
          (rk.length < 2 || rk.first.value >= rk[1].value * 2)) {
        break;
      }
    }
    final rk = _rankVotes(votes);
    r.altTids = rk.map((e) => e.key).toList();
    r.votes = votes;
    var tid = rk.isNotEmpty ? rk.first.key : id.tid;
    var fromUnit = false;
    if (tid == null) {
      // مفيش Terminal ID مقروء: نحدد الوحدة من Merchant ID/اسم الوحدة جوه الـ PDF،
      // ولو الوحدة فيها ماكينة واحدة بس نستخدمها (وتتعلّم للمراجعة)
      final row = findUnitExtraIn([sb.toString()]);
      if (row != null) {
        final same = terminals.entries
            .where((e) => e.value.excelRow == row)
            .toList();
        if (same.length == 1) {
          tid = same.first.key;
          fromUnit = true;
        }
      }
    }
    try {
      final all = sb.toString();
      File('$baseDir/id_debug.txt').writeAsStringSync(
        '##### ${r.pdfName}\ntid=$tid fromUnit=$fromUnit day=${id.day}.${id.month}\n'
        'votes=${rk.map((e) => '${e.key}:${e.value}').join(' , ')}\n'
        '${tid == null ? all.substring(0, all.length > 2500 ? 2500 : all.length) : ''}\n\n',
        mode: FileMode.append,
      );
    } catch (_) {}
    final top = rk.isNotEmpty ? rk.first.value : 0.0;
    final weak =
        tid != null &&
        ((!fromUnit && top < 2) || !_plausibleDay(id.day, id.month));
    if (weak) {
      // مش واضح إنه إيصال ماكينة (توكيل / ملف تاني): تحت المراجعة، من غير تسمية ولا عد
      r.tidUsed = null;
      r.newName = null;
      if (id.day != null && id.month != null) {
        r.dayUsed = id.day;
        r.monthUsed = id.month;
      }
      r.idOk = false;
      r.idNotes.add(
        'الملف ده مش واضح إنه إيصال ماكينة (قراءة ضعيفة للـ Terminal ID)، راجعه',
      );
      r.count = 0;
      r.cntOk = true;
      r.seqBad = false;
      r.detail = 'للمراجعة (مش معدود)';
      return;
    }
    await _applyName(r, f, tid, id.day, id.month);
    if (fromUnit && r.newName != null) {
      r.idOk = false;
      r.idNotes.add(
        'Terminal ID مش واضح، الوحدة اتحددت من Merchant ID/الاسم جوه الـ PDF، راجع',
      );
    }
    // v105: ملف قديم (كل تواريخه قبل الفترة): يتشال لوحده من عد النهارده — بيفضل ظاهر، و ✓ ترجّعه
    final co = _oldCutoff;
    if (co != null && r.newName != null && !_manualPicked.contains(f.path)) {
      final od = oldPdfDay(sb.toString(), co, DateTime.now());
      if (od != null) {
        final op = r.openPath;
        try {
          if (op != null && op != f.path && op.startsWith(destDir)) {
            File(op).deleteSync();
          }
        } catch (_) {}
        r.verdict = -1;
        r.idNotes.add(
          '📅 ملف قديم: تاريخه $od — اتشال من عد النهارده لوحده. لو هو تبع النهارده اضغط «صح ✓»',
        );
        _dbg('OLD_PDF ${r.pdfName}: $od');
      }
    }
  }

  // لو ملفين اتعرفوا على نفس الماكينة: الأقوى (أكتر أصوات) يفضل، والتاني ياخد مرشحه التاني لو قراءته واضحة
  Future<void> _resolveDuplicates() async {
    final groups = <String, List<MResult>>{};
    for (final r in results) {
      if (r.tidUsed != null && r.newName != null && !r.excluded) {
        groups.putIfAbsent(r.tidUsed!, () => <MResult>[]).add(r);
      }
    }
    for (final e in groups.entries) {
      final g = e.value;
      if (g.length < 2) continue;
      g.sort((a, b) => (b.votes[e.key] ?? 0).compareTo(a.votes[e.key] ?? 0));
      for (var i = 1; i < g.length; i++) {
        final r = g[i];
        if (!File(r.srcPath).existsSync()) continue;
        final claimed = results
            .map((x) => x.tidUsed)
            .whereType<String>()
            .toSet();
        String? alt;
        for (final c in r.altTids) {
          if (c == e.key || claimed.contains(c)) continue;
          if ((r.votes[c] ?? 0) >= 1) {
            alt = c;
            break;
          }
        }
        if (alt == null) continue;
        await _applyName(r, File(r.srcPath), alt, r.dayUsed, r.monthUsed);
        if (r.newName != null) {
          r.idOk = false;
          r.idNotes.add(
            'الـ PDF اتعرّف على نفس ماكينة ملف تاني، اتسمّى ماكينة ${terminals[alt]!.orderNum} (المرشح التاني من قراءة الـ PDF)، راجع',
          );
        }
      }
    }
  }

  // بيعلّم الملفات اللي لسه واخدة نفس الماكينة (مفيش حل تلقائي)
  void _flagDuplicates() {
    const tag = 'نفس الماكينة';
    for (final r in results) {
      final had = r.idNotes.any((n) => n.startsWith(tag));
      r.idNotes.removeWhere((n) => n.startsWith(tag));
      if (had && r.idNotes.isEmpty && r.newName != null) r.idOk = true;
    }
    final groups = <String, List<MResult>>{};
    for (final r in results) {
      if (r.tidUsed != null && r.newName != null && !r.excluded) {
        groups.putIfAbsent(r.tidUsed!, () => <MResult>[]).add(r);
      }
    }
    for (final e in groups.entries) {
      if (e.value.length < 2) continue;
      final info = terminals[e.key];
      for (final r in e.value) {
        final others = e.value
            .where((x) => !identical(x, r))
            .map((x) => x.pdfName)
            .join(' ، ');
        r.idOk = false;
        r.idNotes.add(
          '$tag (${info?.orderNum ?? ''} ${info?.unitName ?? ''}) اتعرفت كمان في: $others — راجع',
        );
      }
    }
  }

  Future<void> _applyName(
    MResult r,
    File f,
    String? tid,
    String? day,
    String? month,
  ) async {
    r.idOk = true;
    r.idNotes.clear();
    // نسخة قديمة متسمية للملف ده: نمسحها قبل ما نسمّي من جديد
    if (r.newName != null &&
        r.openPath != null &&
        r.openPath != r.srcPath &&
        r.openPath != f.path &&
        r.openPath!.startsWith(destDir)) {
      try {
        File(r.openPath!).deleteSync();
      } catch (_) {}
    }
    r.newName = null;
    r.tidUsed = tid;
    if (tid == null || !terminals.containsKey(tid)) {
      r.idOk = false;
      r.idNotes.add('مش قادر أعرف الماكينة من الـ PDF');
      return;
    }
    final info = terminals[tid]!;
    r.orderNum = info.orderNum;
    if (day == null || month == null) {
      r.idOk = false;
      r.idNotes.add('مش قادر أعرف التاريخ من الـ PDF');
      return;
    }
    r.dayUsed = day;
    r.monthUsed = month;
    final name = machineNewName(info, day, month);
    var final0 = name;
    // "_2" بس لو فعلاً ملف تاني (من نفس الفحص) واخد نفس الاسم؛ أي ملف قديم في الفولدر بنكتب فوقه
    var k = 2;
    while (results.any((x) => x != r && !x.excluded && x.newName == final0)) {
      final0 = '${name}_$k';
      k++;
    }
    Directory(destDir).createSync(recursive: true);
    final dst = File('$destDir/$final0.pdf');
    if (dst.path != f.path) {
      try {
        if (dst.existsSync()) dst.deleteSync();
      } catch (_) {}
      await f.copy(dst.path);
    }
    r.newName = final0;
    r.openPath = dst.path;
  }

  void _tick(int pg, [int? total]) {
    if (!mounted || _curLabel.isEmpty) return;
    setState(
      () => status = '$_curLabel • صفحة $pg${total != null ? ' / $total' : ''}',
    );
  }

  Future<void> _countAll(TextRecognizer rec, {Set<MResult>? only}) async {
    // ملف التطبيق اتقفل أثناء عدّه 3 مرات: نعدّيه بدل ما نلف في دايرة
    for (final r in results) {
      if (r.pending && r.tries >= 3) {
        r.count = 0;
        r.cntOk = false;
        r.cntNotes.add(
          'العد وقف أكتر من مرة (التطبيق اتقفل). من ⋮ اختار إعادة العد',
        );
      }
    }
    final todo = results
        .where((r) => r.pending && (only == null || only.contains(r)))
        .toList();
    for (var i = 0; i < todo.length; i++) {
      if (stopReq) break;
      final r = todo[i];
      if (r.excluded) continue; // اتعلّم غلط وإحنا بنعد
      r.tries++;
      saveMState(results);
      _curLabel =
          'عدّ الإيصالات ${i + 1} / ${todo.length}: ${r.newName ?? r.pdfName}';
      if (mounted) {
        setState(() {
          status = _curLabel;
          progressValue = i / todo.length;
        });
      }
      try {
        await _countOne(r, rec);
      } on ScanStopped {
        // وقفنا في نص الملف: نسيبه "لسه ما اتعدّش" علشان يتكمل من أول مرة تانية
        r.count = -1;
        r.tries = 0;
        r.cntNotes.clear();
        saveMState(results);
        break;
      } catch (e, st) {
        _dbg('COUNT_ERROR ${r.pdfName}: $e\n$st');
        r.count = 0;
        r.cntOk = false;
        r.cntNotes.add(
          'فشل العد: ${e.toString().split('\n').first}. من ⋮ اختار إعادة العد',
        );
      }
      r.tries = 0;
      saveMState(results);
      if (only == null) {
        logScan(
          tab: 'mach',
          title:
              '${r.cntOk ? '✅' : '⚠️'} ${r.newName ?? r.pdfName}: ${r.count} إيصال',
          text: r.cntNotes.join('\n'),
          bad: !r.cntOk,
          kind: chainRunning ? 'chain' : 'manual',
          openKey: r.key,
        );
      }
      _dbg(
        'COUNT ${i + 1}/${todo.length} ${r.newName ?? r.pdfName} = ${r.count}  RSS=${ProcessInfo.currentRss ~/ 1048576}MB',
      );
      if (!mounted) return;
      setState(() => progressValue = (i + 1) / todo.length);
    }
    _curLabel = '';
  }

  // العد السريع: بيقرا صورة كل صفحة مرة واحدة من غير تحويل PNG ولا شرائح. بيرجّع false لو الملف مش ممسوح
  Future<bool> _countOneFast(
    MResult r,
    TextRecognizer rec,
    Uint8List bytes,
    File src,
  ) async {
    // البحث في الـ bytes بيشتغل في isolate علشان الواجهة ما تهنجش مع الملفات الكبيرة
    // خريطة الصفحات: صورة JPEG لكل صفحة بترتيب صفحات الملف (null = الصفحة دي بتتحوّل لوحدها)
    final plan = await _pdfPagePlanAsync(bytes);
    final ranges = plan.pages;
    if (ranges.isEmpty) return false;
    if (plan.note != null) {
      _dbg('PAGEMAP ${r.pdfName}: ${plan.note}');
      if (plan.review) r.cntOk = false;
      r.cntNotes.add(plan.note!);
    }
    final rendered = <int>{
      for (var i = 0; i < ranges.length; i++)
        if (ranges[i] == null) i,
    };
    // ملف الصفحة: صورة الـ JPEG نفسها، أو تحويل الصفحة دي بس لو مش صورة JPEG
    Future<String> pageFile(int i, String name) async {
      _ensureMTmp();
      final rg = ranges[i];
      if (rg != null) {
        final p = '$mTmpDir/$name.jpg';
        await File(p).writeAsBytes(Uint8List.sublistView(bytes, rg[0], rg[1]));
        return p;
      }
      return _renderPagePng(bytes, i, '$mTmpDir/$name.png', 220);
    }

    var cacheHits = 0, retried = 0;
    // قراءة صفحة: من الذاكرة لو مرحلة التعريف قرت نفس الصورة بالظبط، غير كده OCR عادي.
    // لو قراءة صورة الـ JPEG فشلت (خطأ/وقت)، بنجرب الصفحة دي بس بالتحويل مرة واحدة.
    Future<RecognizedText> readPage(TextRecognizer rr, int i) async {
      final rg = ranges[i];
      if (rg != null) {
        final k = _jpegKey(bytes, rg);
        final c = _ocrCache.remove(k);
        if (c != null) {
          cacheHits++;
          return c;
        }
        try {
          return await _ocrJpegPage(rr, bytes, rg, 'f_$i');
        } catch (e) {
          if (stopReq) rethrow;
          _dbg(
            'FAST_PAGE_RETRY ${r.pdfName} p${i + 1}: ${e.toString().split('\n').first}',
          );
          retried++;
        }
      }
      final p = await _renderPagePng(bytes, i, '$mTmpDir/f_$i.png', 220);
      try {
        return await _ocr(rr, p);
      } finally {
        try {
          File(p).deleteSync();
        } catch (_) {}
      }
    }

    final col = MCollector()..trackDups = true;
    final sw = Stopwatch()..start();
    var total = 0, totalMx = 0, failed = 0, slips = 0, total3 = 0;
    final diff = <String>[];
    final empty = <int>[];
    final pageSm =
        <int, int>{}; // رقم الصفحة -> عدد الإيصالات المعدودة فيها (الطريقة 1)
    final pageSm2 = <int, int>{}; // نفس الشيء بالطريقة 2
    final pageSm3 = <int, int>{}; // نفس الشيء بالطريقة 3 (الأساسية)
    final pageVote = <int, int>{}; // رقم الصفحة -> العدد اللي 3 أنواع علامات أو أكتر متفقين عليه (0 = مفيش اتفاق)
    var total2 = 0;
    final pageAmt = <int, List<double>>{}; // رقم الصفحة -> المبالغ المقروءة
    final pageAmtN = <int, int>{}; // رقم الصفحة -> عدد علامات AMOUNT
    final par = parallelCount;
    // معالجة نتيجة صفحة (بترتيب الصفحات دايماً - نفس المنطق للمتوازي والعادي)
    void process(int i, Object out) {
      try {
        if (out is! RecognizedText) throw out;
        final res = out;
        if (_isIdSlip(res)) {
          slips++;
        } else {
          final sp = _structCount(res);
          _dbg(
            'PAGE ${i + 1}: m1=${sp.sm} m2=${sp.sm2} m3=${sp.sm3} ${sp.types} AMT=${sp.dbgAmt}',
          );
          total += sp.sm;
          total2 += sp.sm2;
          total3 += sp.sm3;
          totalMx += sp.mx;
          if (sp.sm == 0) empty.add(i + 1);
          if ((sp.sm - sp.mx).abs() >= 2)
            diff.add('${i + 1} (${sp.sm} أو ${sp.mx})');
          col.pageH = sp.h;
          col.pages.add(<Anchor>[]);
          col.curPage = i + 1;
          _collect(res, 0, 1, col);
          pageSm[i + 1] = sp.sm;
          pageSm2[i + 1] = sp.sm2;
          pageSm3[i + 1] = sp.sm3;
          pageVote[i + 1] = sp.voteN >= 3 ? sp.vote : 0;
          pageAmt[i + 1] = sp.amts;
          pageAmtN[i + 1] = sp.types['amount'] ?? 0;
        }
      } catch (e) {
        failed++;
        if (failed <= 3)
          _dbg(
            'FAST_PAGE_FAIL ${r.pdfName} p${i + 1}: ${e.toString().split('\n').first}',
          );
      }
    }

    // ⚡ المتوازي: طابور مشترك - كل قارئ بياخد الصفحة اللي عليها الدور أول ما يفضى (بدل ما يستنوا بعض كل صفحتين)،
    // والنتايج بتتعالج بترتيب الصفحات بالظبط زي العد العادي
    if (par) {
      final extra = <TextRecognizer>[
        for (var k = 1; k < _parWorkers; k++)
          TextRecognizer(script: TextRecognitionScript.latin),
      ];
      final recs = <TextRecognizer>[rec, ...extra];
      final outs = List<Object?>.filled(ranges.length, null);
      var next = 0, done = 0, proc = 0;
      void drain() {
        while (proc < ranges.length && outs[proc] != null) {
          process(proc, outs[proc]!);
          outs[proc] = true; // نفضّي الذاكرة
          proc++;
        }
      }

      Future<void> worker(TextRecognizer rr) async {
        while (!stopReq) {
          final i = next++;
          if (i >= ranges.length) return;
          Object out;
          try {
            out = await readPage(rr, i);
          } catch (e) {
            out = e;
          }
          outs[i] = out;
          done++;
          _tick(done, ranges.length);
          drain();
          await Future.delayed(const Duration(milliseconds: 2));
        }
      }

      try {
        _ensureMTmp();
        _tick(1, ranges.length);
        await Future.wait(<Future<void>>[for (final rr in recs) worker(rr)]);
        if (stopReq) throw const ScanStopped();
        drain();
      } finally {
        for (final e in extra) {
          try {
            await e.close();
          } catch (_) {}
        }
      }
    }
    if (!par)
      for (var i = 0; i < ranges.length; i++) {
        if (stopReq) throw const ScanStopped();
        _tick(i + 1, ranges.length);
        Object out;
        try {
          out = await readPage(rec, i);
        } catch (e) {
          out = e;
        }
        process(i, out);
        await Future.delayed(const Duration(milliseconds: 2));
      }
    _dbg(
      'FAST${par ? '-PAR$_parWorkers' : ''} ${r.pdfName}: ${ranges.length} صفحة، ${sw.elapsedMilliseconds ~/ 1000}ث، عدد $total (بالطريقة التانية $totalMx)، فشل $failed'
      '${cacheHits > 0 ? '، من قراءة التعريف $cacheHits' : ''}${rendered.isNotEmpty ? '، اتحولت ${rendered.length}' : ''}${retried > 0 ? '، اتعادت بالتحويل $retried' : ''}',
    );
    if (total == 0 || failed == ranges.length) {
      // مفيش إيصالات اتقرت: الملف بيتعلّم للمراجعة بدل ما يتعد كله تاني بالطريقة البطيئة (اللي نتيجتها مش مضمونة).
      // الصفحات اللي فشلت اتجربت خلاص بالتحويل صفحة صفحة. لو الملف فيه إيصالات: ⋮ ← "عدّ بالطريقة البطيئة"
      r.count = 0;
      r.cntOk = false;
      r.pageCounts = {};
      r.pageWarn = {};
      r.pageNote = {};
      r.amtSum = 0;
      r.amtRead = 0;
      r.cntNotes.add(
        '0 إيصالات — للمراجعة'
        '${failed > 0 ? ' • $failed صفحة فشلت قراءتها' : ''}'
        ' • لو الملف فيه إيصالات: من ⋮ اختار "عدّ بالطريقة البطيئة"',
      );
      r.detail =
          'عدّ سريع${par ? ' متوازي' : ''} • ${ranges.length} صفحة • 0 إيصالات — للمراجعة'
          '${slips > 0 ? ' • أوراق تعريف مُتجاهلة $slips' : ''}'
          ' • ⏱ ${fmtElapsed(Duration(seconds: (sw.elapsedMilliseconds / 1000).round()))}';
      return true;
    }
    // ───── صفحات مشكوك فيها: قراءة تانية بعد إزالة الخط الأحمر + عدّ المستطيلات بالشكل ─────
    // بنعيد بس الصفحات اللي طرق العد اختلفت فيها أو عددها مش زي باقي الصفحات (غير آخر صفحة).
    // البديل بيتقبل بس لو القراءة المنضّفة متفقة مع نفسها (الطرق التلاتة نفس الرقم) وعددها مش أقل من الأصلي
    // (إزالة الأحمر بتكشف إيصالات متغطية، ما بتخفيش إيصالات)، ولو المستطيلات خالفتها بنسيب الأصلي ونعلّم الصفحة.
    final pageNote = <int, String>{};
    final sus = <int>{};
    final keysSorted = pageSm3.keys.toList()..sort();
    for (final k in keysSorted) {
      if (pageSm[k] != pageSm3[k] || pageSm2[k] != pageSm3[k]) sus.add(k);
    }
    if (keysSorted.length >= 4) {
      final lastK0 = keysSorted.last;
      final freq0 = <int, int>{};
      for (final k in keysSorted.where((k) => k != lastK0)) {
        freq0[pageSm3[k]!] = (freq0[pageSm3[k]!] ?? 0) + 1;
      }
      if (freq0.isNotEmpty) {
        final top0 = freq0.entries
            .reduce((a, b) => a.value >= b.value ? a : b)
            .key;
        for (final k in keysSorted.where((k) => k != lastK0)) {
          if (pageSm3[k] != top0) sus.add(k);
        }
      }
    }
    for (final k in (redFixCount ? (sus.toList()..sort()) : <int>[])) {
      if (stopReq) throw const ScanStopped();
      try {
        _ensureMTmp();
        final p1 = await pageFile(k - 1, 'rr_${k - 1}');
        final p2 = '$mTmpDir/rr_${k - 1}_c.jpg';
        // عدّ المستطيلات بيتعمل بس على صورة الـ JPEG (الصفحة المحوّلة خلفيتها شفافة فمش مناسبة له)
        final rect = rendered.contains(k - 1) ? null : await rectCountAsync(p1);
        await redRemoveAsync(p1, p2);
        final res3 = await _ocr(rec, p2);
        final cs = _structCount(res3);
        try {
          File(p1).deleteSync();
        } catch (_) {}
        try {
          File(p2).deleteSync();
        } catch (_) {}
        final o = pageSm3[k]!;
        // الطريقة 2 (m2) بتعدّ علامات الدفع بس (rrn/amount/appr)، وRRN أضعف
        // علامة (في أبيس 2 ص2 اتقري 9 RRN بس من 15)، فبتتأخر بواحد حتى بعد
        // التنضيف. الاتفاق الحقيقي هو m1 == m3؛ تأخّر m2 لوحده مش سبب نرفض
        // تصحيح الطريقتين الأساسيتين متفقين عليه، بشرط m2 ما يعدّيش m3.
        final cOk = cs.sm == cs.sm3 && cs.sm2 <= cs.sm3;
        _dbg(
          'REDFIX ${r.pdfName} p$k: أصلي=${pageSm[k]}/${pageSm2[k]}/$o منضّف=${cs.sm}/${cs.sm2}/${cs.sm3} مستطيلات=${rect ?? '-'}',
        );
        int? pick;
        String? why;
        if (cOk && cs.sm3 >= o && cs.sm3 != o) {
          if (rect != null && rect != cs.sm3 && rect == o) {
            why =
                'القراءة بعد إزالة الأحمر ${cs.sm3} والمستطيلات $rect، فاتحفظ $o (راجع)';
          } else {
            pick = cs.sm3;
            why = 'اتصحّحت من $o لـ ${cs.sm3} بعد إزالة الخط الأحمر';
          }
        } else if (!cOk &&
            rect != null &&
            rect != o &&
            rect == cs.sm3 &&
            rect >= o) {
          pick = rect;
          why = 'اتصحّحت من $o لـ $rect (القراءة المنضّفة والمستطيلات اتفقوا)';
        } else if (rect != null && rect != o && !(cOk && cs.sm3 == o)) {
          why = 'عدد المستطيلات $rect مختلف عن العدد $o (راجع)';
        }
        if (pick != null) {
          pageSm[k] = pick;
          pageSm2[k] = pick;
          pageSm3[k] = pick;
          pageVote.remove(k);
          pageAmt[k] = cs.amts;
          pageAmtN[k] = cs.types['amount'] ?? 0;
        }
        if (why != null) pageNote[k] = why;
      } catch (e) {
        _dbg('REDFIX_FAIL ${r.pdfName} p$k: ${e.toString().split('\n').first}');
      }
      await Future.delayed(const Duration(milliseconds: 2));
    }
    // حماية الزيادة: الورقة بتشيل عدد ثابت (مثلاً 15). صفحة كاملة (مش الأخيرة) عددها أكتر بواحد من الأغلبية
    // وأغلب علامات الإيصال (3 أنواع أو أكتر) متفقة على عدد الأغلبية = الزيادة قراءة مكررة فنرجّعها للأغلبية.
    if (consensusGuard && keysSorted.length >= 4) {
      final lastG = keysSorted.last;
      final bodyG = keysSorted.where((k) => k != lastG).toList();
      final fq = <int, int>{};
      for (final k in bodyG) {
        fq[pageSm3[k]!] = (fq[pageSm3[k]!] ?? 0) + 1;
      }
      if (fq.isNotEmpty) {
        final tp = fq.entries.reduce((a, b) => a.value >= b.value ? a : b);
        if (tp.key > 0 && tp.value >= bodyG.length * 0.6) {
          for (final k in bodyG) {
            final cur = pageSm3[k]!;
            if (cur == tp.key + 1 && pageVote[k] == tp.key) {
              pageNote[k] =
                  'اتصحّحت من $cur لـ ${tp.key}: الصفحة الكاملة ${tp.key} إيصال والعلامات متفقة على ${tp.key} (راجع)';
              _dbg('GUARD ${r.pdfName} p$k: $cur -> ${tp.key}');
              pageSm[k] = tp.key;
              pageSm2[k] = tp.key;
              pageSm3[k] = tp.key;
            }
          }
        }
      }
    }
    if (pageNote.isNotEmpty) {
      total = pageSm.values.fold<int>(0, (a, b) => a + b);
      total2 = pageSm2.values.fold<int>(0, (a, b) => a + b);
      total3 = pageSm3.values.fold<int>(0, (a, b) => a + b);
    }
    final sc = col.finish();
    final total1 = total; // الطريقة 1 (القديمة)
    var dualInfo = '';
    var dualNote = '';
    // العدد الأساسي = الطريقة 3 (التسلسل الرأسي). الطريقتين التانيين (1 و2) للمقارنة والتحذير.
    var chosenM =
        countMethod; // الطريقة اللي اتختار منها العدد (من قايمة طرق العد)
    final pickedTotal = chosenM == 1
        ? total1
        : (chosenM == 2 ? total2 : total3);
    if (pickedTotal <= 0) chosenM = total3 > 0 ? 3 : 1;
    total = chosenM == 1 ? total1 : (chosenM == 2 ? total2 : total3);
    // العدد بيتحدد من القراءة بس. الباتش والسيستم بيتقارنوا بيه في التقرير ومش بيأثروا عليه أبداً.
    // ───── آخر صفحة: قراءة تانية بصورة محسّنة للمقارنة بس (من غير أي مرجع من الباتش أو السيستم) ─────
    if (stopReq) throw const ScanStopped();
    var lastInfo = '';
    final lastKeys = pageSm3.keys.toList()..sort();
    if (lastKeys.isNotEmpty) {
      final lastK = lastKeys.last;
      final lm1 = pageSm[lastK] ?? 0,
          lm2 = pageSm2[lastK] ?? 0,
          lm3 = pageSm3[lastK] ?? 0;
      final curLast = chosenM == 1 ? lm1 : (chosenM == 2 ? lm2 : lm3);
      final lastDisagree = lm1 != lm3 || lm2 != lm3;
      final seqMiss =
          sc.rangeLen != null && sc.full >= total * 0.8 && total != sc.rangeLen;
      lastInfo = ' • آخر صفحة ($lastK): $curLast إيصال';
      if (dualCount || lastDisagree || seqMiss) {
        try {
          final i = lastK - 1;
          _ensureMTmp();
          final p1 = await pageFile(i, 'last_$i');
          final p2 = '$mTmpDir/last_${i}_e.jpg';
          await enhanceImageAsync(p1, p2);
          final res2 = await _ocr(rec, p2);
          final sp2 = _structCount(res2);
          try {
            File(p1).deleteSync();
          } catch (_) {}
          try {
            File(p2).deleteSync();
          } catch (_) {}
          _dbg(
            'LASTPAGE ${r.pdfName} p$lastK: أصلي=$lm1/$lm2/$lm3 محسّن=${sp2.sm}/${sp2.sm2}/${sp2.sm3}',
          );
          if (sp2.sm3 != lm3) {
            r.cntOk = false;
            r.cntNotes.add(
              'آخر صفحة ($lastK) اتقرت مرتين بنتيجتين مختلفتين: $lm3 / ${sp2.sm3} (راجعها)',
            );
          } else {
            lastInfo += ' ✓ اتأكدت بقراءة تانية';
          }
        } catch (e) {
          _dbg('LASTPAGE_FAIL ${r.pdfName}: ${e.toString().split('\n').first}');
        }
      }
    }
    if (total1 != total3 || total2 != total3) {
      final pg = <String>[];
      for (final k in pageSm.keys) {
        if (pageSm[k] != pageSm3[k] || pageSm2[k] != pageSm3[k]) {
          pg.add('$k (${pageSm[k]} / ${pageSm2[k]} / ${pageSm3[k]})');
        }
      }
      final pgTxt = pg.isEmpty ? '' : ' • الصفحات: ${pg.join('، ')}';
      // العدد الأساسي (طريقة 3) بيفضل دايماً، ونعلّم الملف للمراجعة
      dualNote =
          'طرق العد اختلفت: $total1 / $total2 / $total3 (المعروض $total)$pgTxt (راجع)';
    }
    r.count = total;
    r.pageCounts = {
      for (final k in (pageSm3.keys.toList()..sort()))
        k: chosenM == 1
            ? (pageSm[k] ?? 0)
            : (chosenM == 2 ? (pageSm2[k] ?? 0) : (pageSm3[k] ?? 0)),
    };
    r.pageWarn = {
      for (final k in pageSm3.keys)
        if (pageSm[k] != pageSm3[k] || pageSm2[k] != pageSm3[k]) k,
    };
    r.pageNote = Map<int, String>.from(pageNote);
    for (final k in pageNote.keys) {
      r.pageWarn.add(k);
    }
    // أرقام إيصالات ناقصة في صفحة معينة (بس لو أغلب أرقام الـ RRN اتقرت، غير كده الأرقام الناقصة بتبقى مش اتقرت مش مفقودة)
    if (sc.rangeLen != null && sc.full >= total * 0.8) {
      sc.seqMissingByPage.forEach((pg, nums) {
        final txt =
            'أرقام إيصالات ناقصة بعد الصفحة دي: ${nums.take(5).map((n) => n.toString().padLeft(6, '0')).join(' - ')}';
        r.pageNote[pg] = r.pageNote[pg] == null
            ? txt
            : '${r.pageNote[pg]} • $txt';
        r.pageWarn.add(pg);
      });
    }
    r.amtSum = 0;
    r.amtRead = 0;
    pageAmt.forEach((k, v) {
      r.amtRead += v.length;
      for (final x in v) {
        r.amtSum += x;
      }
    });
    r.detail =
        'عدّ سريع${par ? ' متوازي' : ''} • ${ranges.length} صفحة • RRN مقروء ${sc.full}${sc.rangeText}'
        '${slips > 0 ? ' • أوراق تعريف مُتجاهلة $slips' : ''}'
        ' • ⏱ ${fmtElapsed(Duration(seconds: (sw.elapsedMilliseconds / 1000).round()))}';
    if (dualInfo.isNotEmpty) r.detail += dualInfo;
    if (lastInfo.isNotEmpty) r.detail += lastInfo;
    if (dualNote.isNotEmpty) {
      r.cntOk = false;
      r.cntNotes.add(dualNote);
    }
    if (failed > 0) {
      r.cntOk = false;
      r.cntNotes.add('$failed صفحة فشلت قراءتها، العدد ممكن يكون ناقص');
    }
    if (empty.isNotEmpty) {
      r.cntNotes.add('صفحات ما لقيتش فيها إيصالات: ${empty.join('، ')}');
    }
    if (diff.isNotEmpty) {
      r.cntNotes.add(
        'صفحات الطريقتين اختلفوا فيها: ${diff.join('، ')} (راجعها لو العدد مهم)',
      );
    }
    // الصفحات الكاملة غالباً نفس العدد (10 أو 15 مثلاً) وآخر صفحة بس بتقل: نعلّم الصفحة الشاذة
    if (pageSm3.length >= 4) {
      final keys = pageSm3.keys.toList()..sort();
      final lastK = keys.last;
      final body = keys.where((k) => k != lastK).toList();
      final freq = <int, int>{};
      for (final k in body) {
        freq[pageSm3[k]!] = (freq[pageSm3[k]!] ?? 0) + 1;
      }
      final top = freq.entries.reduce((a, b) => a.value >= b.value ? a : b);
      if (top.key > 0 && top.value >= body.length * 0.6) {
        final odd = <String>[];
        for (final k in body) {
          if (pageSm3[k] != top.key) odd.add('$k (${pageSm3[k]})');
        }
        if (pageSm3[lastK]! > top.key)
          odd.add('$lastK (${pageSm3[lastK]}) آخر صفحة أكتر من باقي الصفحات');
        if (odd.isNotEmpty) {
          r.cntNotes.add(
            'أغلب الصفحات ${top.key} إيصال، والصفحات دي مختلفة: ${odd.join('، ')} (راجعها)',
          );
        }
      }
    }
    // نقارن بتسلسل الـ RRN بس لو الأرقام اتقرت كفاية
    if (sc.rangeLen != null && sc.full >= total * 0.8 && total != sc.rangeLen) {
      // فرق أقل من kSoftGap إيصالات (ناقص أو زيادة): ملاحظة تحذير بس ومش مراجعة
      if ((total - sc.rangeLen!).abs() >= kSoftGap) r.seqBad = true;
      final miss = sc.seqMissing
          .take(10)
          .map((n) => n.toString().padLeft(6, '0'))
          .join(' - ');
      r.cntNotes.add(
        'العدد $total بس التسلسل ${sc.rangeLen}'
        '${sc.seqMissing.isNotEmpty ? '\nأرقام مش لاقيها: [ $miss ]${sc.seqMissing.length > 10 ? ' ...' : ''}' : ''}',
      );
    }
    if (sc.otherDay.length >= 3 && sc.otherDay.length >= total * 0.1) {
      r.cntOk = false;
      r.cntNotes.add('مش تبع نفس اليوم: ${sc.otherDay.take(5).join(' ، ')}');
    }
    if (sc.nonPayment) {
      r.cntNotes.add('فيه إيصال إقفال/ملخص/إعادة طباعة (اتجاهل ومش معدود)');
    }
    if (sc.dups.isNotEmpty) {
      // للمعرفة بس: مش بيتخصم من العدد ومش بيدخل الملف في المراجعة
      final es = sc.dups.entries.toList();
      for (final e in es.take(8)) {
        final byPg = <int, int>{};
        for (final p in e.value) {
          byPg[p] = (byPg[p] ?? 0) + 1;
        }
        final pgs = byPg.keys.toList()..sort();
        final where = pgs
            .map((p) => byPg[p]! > 1 ? 'صفحة $p (${byPg[p]} مرات)' : 'صفحة $p')
            .join(' و ');
        r.cntNotes.add('إيصال متكرر رقم ${e.key.substring(6)}: $where');
      }
      if (es.length > 8)
        r.cntNotes.add('إيصال متكرر: و ${es.length - 8} تانيين كمان');
    }
    if (r.newName == null && sc.tid != null) {
      await _applyName(r, src, sc.tid, sc.day, sc.month);
    } else if (sc.tid != null &&
        terminals[sc.tid] != null &&
        r.orderNum != null &&
        terminals[sc.tid]!.orderNum != r.orderNum) {
      r.cntOk = false;
      r.cntNotes.add(
        'العد لقى ماكينة ${terminals[sc.tid]!.orderNum} بس التسمية ماكينة ${r.orderNum}، راجع',
      );
    }
    return true;
  }

  Future<void> _countOne(MResult r, TextRecognizer rec) async {
    File? src;
    if (File(r.srcPath).existsSync()) {
      src = File(r.srcPath);
    } else if (r.openPath != null && File(r.openPath!).existsSync()) {
      src = File(r.openPath!);
    }
    r.cntNotes.clear();
    r.cntOk = true;
    r.seqBad = false;
    if (src == null) {
      r.count = 0;
      r.cntOk = false;
      r.cntNotes.add('الملف الأصلي مش موجود');
      return;
    }
    final bytes = await src.readAsBytes();
    // "عدّ بالطريقة البطيئة" من ⋮ : المرة دي بس الملف ده يتعد بالتحويل + الشرائح (الطريقة القديمة الكاملة)
    final forceSlow = _forceSlow.remove(r.key);
    if (forceSlow) _dbg('FORCE_SLOW ${r.pdfName}');
    if (fastCount && !forceSlow) {
      try {
        if (await _countOneFast(r, rec, bytes, src)) return;
      } on ScanStopped {
        rethrow;
      } catch (e) {
        _dbg('FAST فشل وهنكمل بالطريقة الدقيقة: $e');
      }
      r.cntNotes.clear();
      r.cntOk = true;
      r.seqBad = false;
    }
    final col = MCollector();
    _tmStrips = 0;
    _tmOcr = 0;
    var nPages = 0, tRaster = 0;
    final swAll = Stopwatch()..start();
    double? dpiCache; // مقاس الصفحات في الملف الممسوح واحد: نقيس مرة بس
    // صفحة صفحة (مش الملف كله مرة واحدة) علشان الذاكرة ما تخلصش والتطبيق ما يقفلش
    final failedPages = <int>[];
    var consecFail = 0;
    for (var pg = 1; pg <= 400; pg++) {
      if (stopReq) throw const ScanStopped();
      var got = false;
      Object? lastErr;
      for (var attempt = 0; attempt < 2 && !got; attempt++) {
        try {
          final t0 = swAll.elapsedMilliseconds;
          final dpi = dpiCache ??= await _safeDpi(bytes, pg - 1, 220);
          await for (final page in Printing.raster(
            bytes,
            pages: [pg - 1],
            dpi: dpi,
          )) {
            got = true;
            nPages++;
            _tick(pg);
            final png = await page.toPng();
            tRaster += swAll.elapsedMilliseconds - t0;
            final tp = File('$mTmpDir/m_$pg.png');
            _ensureMTmp();
            await tp.writeAsBytes(png);
            await ocrPageStrips(rec, tp.path, '$mTmpDir/m_${pg}_s', col);
            try {
              tp.deleteSync();
            } catch (_) {}
          }
          lastErr = null;
        } catch (e) {
          lastErr = e;
          if (got && !_pageEnd(e)) {
            failedPages.add(
              pg,
            ); // الصفحة اتقرت جزئياً وفشلت: نسجّلها بدل ما تتبلع
            _dbg(
              'PAGE_FAIL ${r.pdfName} p$pg: ${e.toString().split('\n').first}',
            );
          }
          if (_pageEnd(e) || got)
            break; // آخر صفحة عدّت، أو الصفحة اتقرت جزئياً: ما نعيدهاش
        }
      }
      if (got) {
        consecFail = 0;
        await Future.delayed(const Duration(milliseconds: 5));
        continue;
      }
      if (lastErr == null || _pageEnd(lastErr)) break; // نهاية الملف
      // خطأ مش معروف: لو أول صفحة الملف كله فشل، غير كده نسجّل الصفحة ونكمّل (صفحتين ورا بعض = نهاية الملف)
      if (nPages == 0) throw lastErr;
      _dbg('PAGE_FAIL ${r.pdfName} p$pg: $lastErr');
      failedPages.add(pg);
      consecFail++;
      if (consecFail >= 2) {
        failedPages.removeRange(
          failedPages.length - consecFail,
          failedPages.length,
        );
        break;
      }
    }
    _dbg(
      'PAGES ${r.pdfName}: $nPages صفحة، المجموع ${swAll.elapsedMilliseconds ~/ 1000}ث '
      '(raster+png ${tRaster ~/ 1000}ث، شرائح ${_tmStrips ~/ 1000}ث، OCR ${_tmOcr ~/ 1000}ث)',
    );
    final sc = col.finish();
    r.count = sc.count;
    if (failedPages.isNotEmpty) {
      r.cntOk = false;
      r.cntNotes.add(
        'صفحات فشلت قراءتها: ${failedPages.join('، ')}، العدد ممكن يكون ناقص',
      );
    }
    r.detail =
        'RRN كامل ${sc.full} • ناقص القراءة ${sc.partial}${sc.rangeText}'
        '${col.slips > 0 ? ' • أوراق تعريف مُتجاهلة ${col.slips}' : ''}'
        ' • ⏱ ${fmtElapsed(Duration(seconds: (swAll.elapsedMilliseconds / 1000).round()))}';
    if (!sc.agree) {
      // فرق أقل من kSoftGap إيصالات (ناقص أو زيادة): ملاحظة تحذير بس ومش مراجعة
      if ((sc.count - sc.rangeLen!).abs() >= kSoftGap) r.seqBad = true;
      r.cntNotes.add(sc.seqNote);
    }
    if (sc.otherDay.isNotEmpty) {
      r.cntOk = false;
      r.cntNotes.add('مش تبع نفس اليوم: ${sc.otherDay.join(' ، ')}');
    }
    if (sc.nonPayment) {
      r.cntNotes.add('فيه إيصال إقفال/ملخص/إعادة طباعة (اتجاهل ومش معدود)');
    }
    if (r.newName == null && sc.tid != null) {
      // التعريف السريع فشل: نسمّي من نتيجة العد الكاملة
      await _applyName(r, src, sc.tid, sc.day, sc.month);
    } else if (sc.tid != null &&
        terminals[sc.tid] != null &&
        r.orderNum != null &&
        terminals[sc.tid]!.orderNum != r.orderNum) {
      r.cntOk = false;
      r.cntNotes.add(
        'العد لقى ماكينة ${terminals[sc.tid]!.orderNum} بس التسمية ماكينة ${r.orderNum}، راجع',
      );
    }
  }

  // ملفات المستخدم طلب لها العد بالطريقة البطيئة (مرة واحدة)
  final Set<String> _forceSlow = <String>{};

  Future<void> recount(MResult r, {bool slow = false}) async {
    if (slow) {
      _forceSlow.add(r.key);
    } else {
      _forceSlow.remove(r.key);
    }
    r.count = -1;
    r.tries = 0;
    saveMState(results);
    if (mounted)
      setState(() => status = 'اتعلّم للعد. اضغط \"فحص إيصالات الدفع\".');
  }

  List<String> missingMachines() {
    final ign = loadIgnoredMachines();
    final got = results
        .where((r) => !r.excluded)
        .map((r) => r.orderNum)
        .whereType<int>()
        .toSet();
    final out = <String>[];
    for (var n = 1; n <= machineCount; n++) {
      final tid = numToTid[n];
      if (tid == null || (terminals[tid]?.spare ?? true) || ign.contains(n))
        continue;
      if (!got.contains(n)) out.add('$n ${terminals[tid]!.unitName}');
    }
    return out;
  }

  Future<void> openReport(MResult r) async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ReceiptReportPage(
          r: r,
          canEdit: !busy,
          onChanged: () {
            saveMState(results);
            if (mounted) setState(() {});
          },
          onOpenPdf: () => openPdf(r.openPath),
          onRecount: () => recount(r),
          onVerdict: (v) => setVerdict(r, v, toggle: false),
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  Future<void> openOverview() async {
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => MachinesReportPage(
          results: results,
          missing: missingMachines(),
          openReport: openReport,
        ),
      ),
    );
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !busy,
      onPopInvokedWithResult: (didPop, _) async {
        if (!didPop && busy) {
          // الفحص شغال: ما نقفلش الشاشة، نرجّع التطبيق للخلفية بس علشان الفحص يكمّل
          _dbg('BACK while busy -> moveToBack');
          try {
            await _chan.invokeMethod('moveToBack');
          } catch (_) {}
        }
      },
      child: _buildScaffold(context),
    );
  }

  Widget _buildScaffold(BuildContext context) {
    AppSettings.of(context);
    final missing = results.isEmpty ? <String>[] : missingMachines();
    final reviewN = results.where((r) => !r.ok).length;
    final pendCount = results.where((r) => r.pending).length;
    final named = results.where((r) => r.newName != null && !r.excluded).length;
    final totalRc = results.fold<int>(
      0,
      (a, r) => a + (r.count > 0 && !r.excluded ? r.count : 0),
    );
    final visRes = _visibleResults();
    final mCounts = <int, int>{};
    for (final r in results) {
      if (r.excluded || r.orderNum == null || r.count < 0) continue;
      mCounts[r.orderNum!] = (mCounts[r.orderNum!] ?? 0) + r.count;
    }
    machCountByNum = mCounts;
    _syncBadge(machBadge, reviewN);
    machBusyG = busy;
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 54,
        titleSpacing: 12,
        title: const AppTitle(),
        actions: [
          const NotificationBellButton(),
          const HeaderButtons(),
          _moreMenu(context, busy: busy),
        ],
      ),
      bottomNavigationBar: _scanBar(
        busy: busy,
        stopReq: stopReq,
        onStop: () => setState(() {
          chainAbort = true;
          stopReq = true;
        }),
        thisLabel: 'فحص إيصالات الدفع',
        onScanThis: () => _startCountAll(),
        progress: progressValue,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
        children: [
          _settingsCollapsed(
            context,
            '${pdfDir != null ? baseName(pdfDir!) : _l(context, 'واتساب', 'WhatsApp')} • ${_periodLabelOf(days)}'
            ' • ${_l(context, 'المخرجات', 'Output')}: ${destDir == defaultMDest ? _l(context, 'الافتراضي', 'Default') : baseName(destDir)}'
            '${autoScan ? ' • ${_l(context, 'فحص تلقائي ✓', 'Auto-scan ✓')}' : ''}',
            [
              _switchRow(
                'فحص تلقائي خفيف (يعدّ الملف الجديد لوحده ويبعتلك إشعار بالنتيجة)',
                autoScan,
                (v) => _setAuto(v),
              ),
              _countMethodsPanel(busy: busy, onChanged: () => setState(() {})),
              const Divider(height: 4),
              _sourceChips(
                context,
                busy: busy,
                days: days,
                onDays: (d) {
                  setState(() => days = d);
                  sharedDays.value = d;
                },
                periodLabel: _periodLabelOf(days),
                sourcePath: pdfDir,
                onPickSource: pickDir,
                onUseWhatsApp: () {
                  savePdfDir(null);
                  setState(() => pdfDir = null);
                },
              ),
              _outputCard(
                context,
                busy: busy,
                outPath: destDir,
                outIsDefault: destDir == defaultMDest,
                onPickOut: pickOut,
                onUseDefaultOut: useDefaultOut,
                onOpenOut: openDest,
              ),
            ],
          ),
          _runAllCard(),
          _statusBox(status),
          const SizedBox(height: 6),
          _statHero(
            context,
            Icons.folder_copy_outlined,
            'ملفات',
            '${results.length}',
            [
              _statChip(
                Icons.drive_file_rename_outline,
                'اتسمّى',
                '$named',
                Colors.blueGrey,
              ),
              _statChip(
                Icons.receipt_long,
                'إيصالات',
                '$totalRc',
                Colors.blueGrey,
              ),
              _statChip(
                Icons.hourglass_bottom,
                'لسه',
                '$pendCount',
                kWarn,
              ),
              _statChip(
                Icons.fact_check_outlined,
                'مراجعة',
                '$reviewN',
                kReviewTone,
              ),
            ],
          ),
          const SizedBox(height: 6),
          _actionRow([
            _quickBtnG(
              context,
              Icons.note_add_outlined,
              'يدوي',
              busy ? null : pickManualPdfs,
              primary: true,
            ),
            _quickBtnG(
              context,
              Icons.drive_file_move_outlined,
              _l(context, 'نقل', 'Move'),
              (busy && !namingDone) || results.every((r) => r.excluded)
                  ? null
                  : transferGood,
              primary: true,
            ),
            _quickBtnG(
              context,
              Icons.chat_outlined,
              'إرسال الكل ($named)',
              (busy && !namingDone) || named == 0 ? null : shareAll,
              primary: true,
            ),
            _actionDivider(),
            _quickBtnG(
              context,
              Icons.insights,
              _l(context, 'التقرير', 'Report'),
              results.isEmpty ? null : openOverview,
            ),
          ]),
          const SizedBox(height: 4),
          _filterRowCompact(
            reviewOnly,
            results.length,
            reviewN,
            (v) => setState(() => reviewOnly = v),
          ),
          _reviewTools(
            context,
            hint: _l(
              context,
              'اسحب أي ملف لتعليمه: صح ✓ أو غلط ✗',
              'Swipe any file to mark it: OK ✓ or wrong ✗',
            ),
            count: reviewN,
            reviewOnly: reviewOnly,
            busy: busy,
            onRestOk: markRestOk,
          ),
          if (results.isNotEmpty)
            _listTools(
              context,
              remaining: reviewN,
              total: results.length,
              controller: _searchCtl,
              onQuery: (v) => setState(() => _q = v),
              sort: _sort,
              sortLabels: [
                _l(context, 'الترتيب الأصلي', 'Original order'),
                _l(context, 'رقم الماكينة', 'Machine number'),
                _l(context, 'الأكبر فرقاً', 'Largest gap'),
                _l(context, 'الأكثر إيصالات', 'Most receipts'),
              ],
              onSort: (v) => setState(() => _sort = v),
            ),
          if (missing.isNotEmpty) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: _tintBg(context, kWarn),
                border: Border.all(color: _tintBorder(context, kWarn)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '⚠️ ماكينات ما وصلش ملفها (${missing.length}): ${missing.join(' ، ')}',
                style: const TextStyle(fontSize: kFsMd),
              ),
            ),
          ],
          const SizedBox(height: 10),
          if (results.isEmpty && busy) const _SkeletonList(),
          if (results.isEmpty && !busy)
            _emptyState(
              context,
              Icons.folder_copy,
              _l(context, 'مفيش ملفات لسه', 'No files yet'),
              _l(
                context,
                'اضغط "فحص إيصالات الدفع" علشان نقرا ملفات الـ PDF ونسمّيها.',
                'Tap "Scan payment receipts" to read and rename the PDF files.',
              ),
            ),
          if (results.isNotEmpty && visRes.isEmpty)
            Padding(
              padding: const EdgeInsets.all(24),
              child: Center(
                child: w.Text(_l(context, 'مفيش نتايج.', 'No results.')),
              ),
            ),
          for (final r in visRes)
            Builder(
              builder: (context) {
                final match = _batchMatch(r);
                final soft = _batchSoft(r);
                final stripColor = _mStripColor(r);
                final Color? cardTint = r.excluded
                    ? _tintBg(context, Colors.grey, strong: true)
                    : (match == null
                          ? null
                          : (match
                                ? _tintBg(context, kOk)
                                : (soft
                                      ? _tintBg(context, kWarn)
                                      : _tintBg(context, kErr))));
                return Dismissible(
                  key: ObjectKey(r),
                  confirmDismiss: (dir) async {
                    HapticFeedback.lightImpact();
                    setVerdict(
                      r,
                      dir == DismissDirection.startToEnd ? 1 : -1,
                      toggle: false,
                    );
                    return false;
                  },
                  background: Container(
                    color: _tintBg(context, kOk, strong: true),
                    alignment: AlignmentDirectional.centerStart,
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: const Text(
                      'صح ✓',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                  secondaryBackground: Container(
                    color: _tintBg(context, kErr, strong: true),
                    alignment: AlignmentDirectional.centerEnd,
                    padding: const EdgeInsets.symmetric(horizontal: 20),
                    child: const Text(
                      'غلط ✗',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                  child: TweenAnimationBuilder<Color?>(
                    tween: ColorTween(
                      end:
                          cardTint ??
                          Theme.of(context).colorScheme.surfaceContainerLow,
                    ),
                    duration: const Duration(milliseconds: 350),
                    builder: (context, cardCol, _) => Card(
                      margin: const EdgeInsets.symmetric(vertical: 2),
                      clipBehavior: Clip.antiAlias,
                      color: cardCol,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 350),
                        decoration: BoxDecoration(
                          border: BorderDirectional(
                            start: BorderSide(color: stripColor, width: 4),
                          ),
                        ),
                        child: InkWell(
                          onTap: () => openReport(r),
                          child: Padding(
                            padding: const EdgeInsetsDirectional.fromSTEB(
                              12,
                              5,
                              4,
                              5,
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                Expanded(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      _mTitle(context, r),
                                      const SizedBox(height: 2),
                                      _mSubtitle(context, r, busy),
                                    ],
                                  ),
                                ),
                                SizedBox(
                                  width: 52,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      PopupMenuButton<String>(
                                        tooltip: tr('المزيد'),
                                        padding: EdgeInsets.zero,
                                        onSelected: (v) {
                                          if (v == 'report') {
                                            openReport(r);
                                          } else if (v == 'open') {
                                            openPdf(r.openPath);
                                          } else if (v == 'share') {
                                            shareOne(r);
                                          } else if (v == 'recount') {
                                            recount(r);
                                          } else if (v == 'recountSlow') {
                                            recount(r, slow: true);
                                          } else if (v == 'assign') {
                                            assignMachine(r);
                                          } else if (v == 'clear') {
                                            setVerdict(r, 0, toggle: false);
                                          }
                                        },
                                        itemBuilder: (_) => [
                                          PopupMenuItem(
                                            value: 'report',
                                            child: w.Text(
                                              _l(
                                                context,
                                                'تقرير الإيصال',
                                                'Receipt report',
                                              ),
                                            ),
                                          ),
                                          PopupMenuItem(
                                            value: 'open',
                                            child: w.Text(
                                              _l(
                                                context,
                                                'فتح الملف',
                                                'Open file',
                                              ),
                                            ),
                                          ),
                                          PopupMenuItem(
                                            value: 'share',
                                            enabled:
                                                r.newName != null &&
                                                !r.excluded,
                                            child: const Text('إرسال الملف'),
                                          ),
                                          PopupMenuItem(
                                            value: 'assign',
                                            enabled: !busy,
                                            child: const Text('تحديد الماكينة'),
                                          ),
                                          PopupMenuItem(
                                            value: 'recount',
                                            enabled: !busy,
                                            child: const Text('إعادة العد'),
                                          ),
                                          PopupMenuItem(
                                            value: 'recountSlow',
                                            enabled: !busy,
                                            child: const Text(
                                              'عدّ بالطريقة البطيئة',
                                            ),
                                          ),
                                          if (r.verdict != 0)
                                            const PopupMenuItem(
                                              value: 'clear',
                                              child: Text('إلغاء علامة صح/غلط'),
                                            ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

// ───────────────────── جدول المطابقة الشامل (3 في 1): الباتش × السيستم × إيصالات الدفع ─────────────────────
class ReconcilePage extends StatelessWidget {
  const ReconcilePage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: 54,
        title: w.Text(
          _l(context, 'جدول المطابقة الشامل (3 في 1)', '3-in-1 Reconciliation'),
        ),
        actions: const [HeaderButtons()],
      ),
      body: const _ReconcileBody(),
    );
  }
}

class _ReconcileBody extends StatefulWidget {
  const _ReconcileBody();

  @override
  State<_ReconcileBody> createState() => _ReconcileBodyState();
}

class _ReconcileBodyState extends State<_ReconcileBody> {
  bool onlyDiffs = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final nums = <int>{
      ...batchAmtByNum.keys,
      ...sysAmtByNum.keys,
      ...batchTxnByNum.keys,
      ...sysTxnByNum.keys,
      ...machCountByNum.keys,
    }.toList()..sort();

    var okCount = 0;
    var amtDiffCount = 0;
    var cntDiffCount = 0;
    final rows = <Map<String, dynamic>>[];

    for (final n in nums) {
      final bAmt = batchAmtByNum[n];
      final sAmt = sysAmtByNum[n];
      final amtDiff = (bAmt != null && sAmt != null)
          ? round2(bAmt - sAmt)
          : null;
      final amtBad = amtDiff != null && amtDiff != 0;

      final refCnt = sysTxnByNum[n] ?? batchTxnByNum[n];
      final mCnt = machCountByNum[n];
      final cntDiff = (refCnt != null && mCnt != null) ? (mCnt - refCnt) : null;
      final cntBad = cntDiff != null && cntDiff != 0;

      final anyBad = amtBad || cntBad;
      if (amtBad) amtDiffCount++;
      if (cntBad) cntDiffCount++;
      if (!anyBad && (amtDiff != null || cntDiff != null)) okCount++;

      if (onlyDiffs && !anyBad) continue;
      rows.add({
        'n': n,
        'bAmt': bAmt,
        'sAmt': sAmt,
        'amtDiff': amtDiff,
        'amtBad': amtBad,
        'refCnt': refCnt,
        'refIsSys': sysTxnByNum.containsKey(n),
        'mCnt': mCnt,
        'cntDiff': cntDiff,
        'cntBad': cntBad,
        'anyBad': anyBad,
      });
    }

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
          child: Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    _flagChip(context, '✅ مطابق: $okCount', kOk),
                    if (amtDiffCount > 0)
                      _flagChip(
                        context,
                        '💰 فروق مبالغ: $amtDiffCount',
                        kErr,
                      ),
                    if (cntDiffCount > 0)
                      _flagChip(
                        context,
                        '📄 فروق أعداد: $cntDiffCount',
                        kReviewTone,
                      ),
                  ],
                ),
              ),
              FilterChip(
                label: Text(
                  _l(context, 'الفروق فقط', 'Diffs only'),
                  style: const TextStyle(fontSize: kFsSm),
                ),
                selected: onlyDiffs,
                onSelected: (v) => setState(() => onlyDiffs = v),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: rows.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: w.Text(
                      nums.isEmpty
                          ? _l(
                              context,
                              'شغّل فحص التقفيل أو إيصالات الدفع الأول علشان تظهر المقارنة.',
                              'Run Closing or Payment Receipts scan first to see the comparison.',
                            )
                          : _l(
                              context,
                              'مفيش فروق — كله مطابق ✓',
                              'No differences — all matched ✓',
                            ),
                      textAlign: TextAlign.center,
                      style: TextStyle(color: cs.onSurfaceVariant),
                    ),
                  ),
                )
              : ListView.builder(
                  padding: const EdgeInsets.all(8),
                  itemCount: rows.length,
                  itemBuilder: (c, i) {
                    final r = rows[i];
                    final n = r['n'] as int;
                    final tid = numToTid[n];
                    final unit = tid != null ? terminals[tid]?.unitName : null;
                    final bAmt = r['bAmt'] as double?;
                    final sAmt = r['sAmt'] as double?;
                    final amtDiff = r['amtDiff'] as double?;
                    final amtBad = r['amtBad'] as bool;
                    final refCnt = r['refCnt'] as int?;
                    final refIsSys = r['refIsSys'] as bool;
                    final mCnt = r['mCnt'] as int?;
                    final cntDiff = r['cntDiff'] as int?;
                    final cntBad = r['cntBad'] as bool;
                    final anyBad = r['anyBad'] as bool;

                    return Card(
                      margin: const EdgeInsets.symmetric(vertical: 3),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                        side: BorderSide(
                          color: anyBad
                              ? _tone(context, kErr)
                              : cs.outlineVariant,
                          width: anyBad ? 1.5 : 1.0,
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: w.Text(
                                    '${machineLabel(n, unit)}${tid != null ? '  ($tid)' : ''}',
                                    style: const TextStyle(
                                      fontWeight: FontWeight.bold,
                                      fontSize: kFsMd,
                                    ),
                                  ),
                                ),
                                Icon(
                                  anyBad
                                      ? Icons.warning_amber
                                      : Icons.check_circle,
                                  size: 20,
                                  color: anyBad
                                      ? _tone(context, kErr)
                                      : _tone(context, kOk),
                                ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                Expanded(
                                  child: w.Text(
                                    'الباتش: ${bAmt != null ? _fmtMoney(bAmt) : '—'}\n'
                                    'السيستم: ${sAmt != null ? _fmtMoney(sAmt) : '—'}',
                                    style: const TextStyle(fontSize: kFsSm),
                                  ),
                                ),
                                Expanded(
                                  child: w.Text(
                                    '${refIsSys ? 'إلكترونية السيستم' : 'معاملات الباتش'}: ${refCnt ?? '—'}\n'
                                    'إيصالات الدفع: ${mCnt ?? '—'}',
                                    style: const TextStyle(fontSize: kFsSm),
                                  ),
                                ),
                              ],
                            ),
                            if (amtBad || cntBad) ...[
                              const SizedBox(height: 6),
                              Wrap(
                                spacing: 6,
                                runSpacing: 4,
                                children: [
                                  if (amtBad)
                                    _flagChip(
                                      context,
                                      '💰 فرق مبلغ: ${amtDiff! > 0 ? '+' : ''}${amtDiff.toStringAsFixed(2)} ج.م',
                                      kErr,
                                    ),
                                  if (cntBad)
                                    _flagChip(
                                      context,
                                      '📄 فرق عدد: ${cntDiff! > 0 ? '+' : ''}$cntDiff إيصال',
                                      kReviewTone,
                                    ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

// ───────────────────── شاشة إدارة الماكينات (بديل ignore.txt والكود الثابت) ─────────────────────
class MachinesManagerPage extends StatefulWidget {
  const MachinesManagerPage({super.key});

  @override
  State<MachinesManagerPage> createState() => _MachinesManagerPageState();
}

class _MachinesManagerPageState extends State<MachinesManagerPage> {
  late Set<int> ignored = loadIgnoredMachines();

  Future<void> _editMachine(String tid) async {
    final cur = terminals[tid];
    if (cur == null) return;
    var row = cur.excelRow;
    var spare = cur.spare;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setS) => AlertDialog(
          title: w.Text('${machineLabel(cur.orderNum, cur.unitName)} ($tid)'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<int>(
                value: row,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'الوحدة',
                  isDense: true,
                ),
                items: [
                  for (final e in rowNames.entries)
                    DropdownMenuItem<int>(value: e.key, child: w.Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) setS(() => row = v);
                },
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('ماكينة احتياطي (لا تُحسب ناقصة)'),
                value: spare,
                onChanged: (v) => setS(() => spare = v),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('حفظ'),
            ),
          ],
        ),
      ),
    );
    if (ok == true) {
      saveTerminalOverride(tid, row, spare);
      if (mounted) setState(() {});
    }
  }

  Future<void> _addMachine() async {
    final tidCtl = TextEditingController();
    var row = 2;
    var spare = false;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setS) => AlertDialog(
          title: const Text('إضافة ماكينة جديدة'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: tidCtl,
                keyboardType: TextInputType.number,
                maxLength: 8,
                decoration: const InputDecoration(
                  labelText: 'رقم الترمنل (8 أرقام)',
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<int>(
                value: row,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'الوحدة',
                  isDense: true,
                ),
                items: [
                  for (final e in rowNames.entries)
                    DropdownMenuItem<int>(value: e.key, child: w.Text(e.value)),
                ],
                onChanged: (v) {
                  if (v != null) setS(() => row = v);
                },
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('ماكينة احتياطي'),
                value: spare,
                onChanged: (v) => setS(() => spare = v),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('إضافة'),
            ),
          ],
        ),
      ),
    );
    final tid = tidCtl.text.trim();
    tidCtl.dispose();
    if (ok != true) return;
    final n = addManualTerminal(tid, row, spare: spare);
    if (!mounted) return;
    if (n == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('الترمنل لازم يكون 8 أرقام ومش موجود قبل كده.'),
        ),
      );
      return;
    }
    setState(() {});
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: w.Text('✅ تمت إضافة ماكينة $n ($tid)')));
  }

  // v103: نفس شكل «إدارة الماكينات» القديم بتاع النسخة العامة (أزرار اللصق فوق + سطر الملخص + صندوق التنبيهات + كروت)،
  // وكل وظايف v102 جوه ⋮ أو بالضغطة الطويلة على الكارت
  final List<String> _warnings = [];

  // ───── لصق عمود كامل (Terminal IDs / Merchant IDs / أسامي) ─────
  Future<void> _pasteColumn(String kind) async {
    final title = kind == 'tid'
        ? 'لصق Terminal IDs'
        : kind == 'merchant'
        ? 'لصق Merchant IDs'
        : 'لصق أسامي الوحدات';
    final txt = TextEditingController();
    final start = TextEditingController(text: '1');
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: w.Text(title),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: start,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(labelText: tr('ابدأ من ماكينة رقم')),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: txt,
                maxLines: 8,
                textDirection: kind == 'name'
                    ? TextDirection.rtl
                    : TextDirection.ltr,
                decoration: InputDecoration(
                  hintText: tr('سطر لكل ماكينة'),
                  border: const OutlineInputBorder(),
                ),
              ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  icon: const Icon(Icons.paste, size: 18),
                  label: const Text('لصق من الحافظة'),
                  onPressed: () async {
                    final d = await Clipboard.getData('text/plain');
                    if (d?.text != null) txt.text = d!.text!;
                  },
                ),
              ),
              const Text(
                'السطر الفاضي بيتخطّى (الماكينة بتفضل زي ما هي). لو العمود أطول من القايمة بيتضاف سطور جديدة.',
                style: TextStyle(fontSize: kFsSm),
              ),
              if (kind == 'tid')
                const Text(
                  'لماكينة جديدة: الصق عمودين من إكسيل (Terminal ID واسم الوحدة جنب بعض)، لأن POS2 مبيعملش وحدات جديدة.',
                  style: TextStyle(fontSize: kFsSm),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('تطبيق'),
          ),
        ],
      ),
    );
    final text = txt.text;
    final s = int.tryParse(start.text.trim()) ?? 1;
    txt.dispose();
    start.dispose();
    if (ok != true) return;
    final plan = planMachinesPaste(kind, s < 1 ? 1 : s, text);
    await _confirmPlan(plan, 'تطبيق اللصق؟', 'طبّق', paste: true);
  }

  // نفس ملخص الاستيراد: مفيش أي تغيير بيحصل قبل ما توافق
  Future<void> _confirmPlan(
    MachineImportPlan plan,
    String title,
    String okLabel, {
    bool paste = false,
  }) async {
    final lines = [
      for (final o in plan.ops)
        '${_mxOpLine(o)}${o.kind == 'update' && !isExtraTerminal(o.tid) ? ' (ماكينة أصلية)' : ''}',
    ];
    if (plan.ops.isEmpty) {
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('مفيش حاجة هتتغير'),
          content: SingleChildScrollView(
            child: w.Text(
              [
                'ماكينات زي ما هي: ${plan.same}',
                if (plan.bad.isNotEmpty) '\nسطور اتجاهلت:',
                ...plan.bad.take(15),
              ].join('\n'),
            ),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('تمام'),
            ),
          ],
        ),
      );
      if (paste && plan.bad.isNotEmpty) {
        setState(() => _warnings.addAll(plan.bad));
      }
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: w.Text(title),
        content: SingleChildScrollView(
          child: w.Text(
            [
              'إضافة: ${plan.count('add')} • تعديل: ${plan.count('update')} • رجوع: ${plan.count('restore')} • مسح: ${plan.count('delete')} • زي ما هي: ${plan.same}',
              '',
              ...lines.take(30),
              if (lines.length > 30) '... و${lines.length - 30} تانيين',
              if (plan.warn.isNotEmpty) '\nتنبيهات (${plan.warn.length}):',
              ...plan.warn.take(10),
              if (plan.bad.isNotEmpty) '\nسطور هتتجاهل (${plan.bad.length}):',
              ...plan.bad.take(15),
              '',
              paste
                  ? 'أي ماكينة مش في اللصق هتفضل زي ما هي.'
                  : 'أي ماكينة مش مكتوبة في الملف هتفضل زي ما هي.',
            ].join('\n'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: w.Text(okLabel),
          ),
        ],
      ),
    );
    if (ok != true) return;
    applyMachinesImport(plan);
    if (!mounted) return;
    setState(() {
      ignored = loadIgnoredMachines();
      if (paste) _warnings.addAll([...plan.warn, ...plan.bad]);
    });
    _snack(
      paste
          ? 'اتلصق ${plan.ops.length}${plan.bad.isNotEmpty ? ' • اتخطّى ${plan.bad.length}' : ''}'
          : '📥 اتستورد: ${plan.ops.length} تغيير',
    );
  }

  Future<void> _showDeleted() async {
    await showDialog<void>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setS) {
          final deleted = deletedTerminals.entries.toList();
          return AlertDialog(
            title: w.Text('الماكينات الممسوحة (${deleted.length})'),
            content: SizedBox(
              width: double.maxFinite,
              child: deleted.isEmpty
                  ? const Text('مفيش ماكينات ممسوحة.')
                  : ListView(
                      shrinkWrap: true,
                      children: [
                        for (final e in deleted)
                          ListTile(
                            dense: true,
                            leading: const Icon(Icons.delete_outline),
                            title: w.Text(
                              machineUnitLabel(
                                (e.value['row'] as num?)?.toInt() ?? 0,
                              ),
                              style: const TextStyle(
                                decoration: TextDecoration.lineThrough,
                              ),
                            ),
                            subtitle: w.Text('TID: ${e.key}'),
                            trailing: TextButton(
                              onPressed: () {
                                _restore(e.key);
                                setS(() {});
                              },
                              child: w.Text(_l(context, 'رجّعها', 'Restore')),
                            ),
                          ),
                      ],
                    ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(c),
                child: const Text('تمام'),
              ),
            ],
          );
        },
      ),
    );
  }

  // الضغطة الطويلة على الكارت: الحالة / نقل / تأكيد 🆕 / مسح
  Future<void> _rowMenu(String tid) async {
    final st = machineStatus(tid, ignored);
    final learned = isLearnedTerminal(tid);
    final v = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final o in const [
                ['active', 'نشطة'],
                ['spare', 'احتياطي (مبتتحسبش ناقصة)'],
                ['off', 'واقفة (مبتتحسبش ناقصة)'],
              ])
                ListTile(
                  leading: Icon(
                    st == o[0]
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                  ),
                  title: w.Text(o[1]),
                  onTap: () => Navigator.pop(c, 'st:${o[0]}'),
                ),
              const Divider(height: 1),
              ListTile(
                leading: const Icon(Icons.swap_horiz),
                title: w.Text(
                  _l(context, 'نقل لوحدة تانية / تعديل', 'Move to another unit / edit'),
                ),
                onTap: () => Navigator.pop(c, 'edit'),
              ),
              if (learned)
                ListTile(
                  leading: const Icon(Icons.check_circle_outline),
                  title: w.Text(
                    _l(context, '✅ تمام، دي ماكينة صح', '✅ OK, this machine is correct'),
                  ),
                  onTap: () => Navigator.pop(c, 'confirm'),
                ),
              ListTile(
                leading: Icon(Icons.delete_outline, color: _tone(c, kErr)),
                title: w.Text(
                  _l(context, '🗑 امسح الماكينة', '🗑 Delete machine'),
                  style: TextStyle(color: _tone(c, kErr)),
                ),
                onTap: () => Navigator.pop(c, 'delete'),
              ),
            ],
          ),
        ),
      ),
    );
    if (v != null) await _onMachineMenu(tid, v);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final nums = [
      for (final n in numToTid.keys.toList()..sort())
        if (terminals[numToTid[n]] != null) n,
    ];
    final fileOff = ignoreFileMachines();
    final deleted = deletedTerminals.length;
    final learnedN = nums.where((n) => isLearnedTerminal(numToTid[n]!)).length;
    final offN = nums
        .where((n) => machineStatus(numToTid[n]!, ignored) != 'active')
        .length;
    return Scaffold(
      appBar: AppBar(
        title: const Text('إدارة الماكينات'),
        actions: [
          PopupMenuButton<String>(
            onSelected: (v) {
              if (v == 'export') _export();
              if (v == 'import') _import();
              if (v == 'learn') {
                setState(() => setAutoLearnMachines(!autoLearnMachines));
              }
              if (v == 'deleted') _showDeleted();
              if (v == 'restoreAll') _restoreAll();
            },
            itemBuilder: (_) => [
              const PopupMenuItem(
                value: 'export',
                child: Text('تصدير نسخة إكسيل (احتياطي)'),
              ),
              const PopupMenuItem(
                value: 'import',
                child: Text('استيراد من إكسيل'),
              ),
              const PopupMenuDivider(),
              CheckedPopupMenuItem(
                value: 'learn',
                checked: autoLearnMachines,
                child: const Text('تعلّم الماكينات الجديدة من الإيصالات تلقائياً'),
              ),
              PopupMenuItem(
                value: 'deleted',
                child: w.Text('الماكينات الممسوحة ($deleted)'),
              ),
              if (deleted > 0)
                PopupMenuItem(
                  value: 'restoreAll',
                  child: w.Text('↩️ رجّع كل الماكينات الممسوحة ($deleted)'),
                ),
            ],
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 8, 0),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  _mini(Icons.pin, 'لصق Terminal IDs', () => _pasteColumn('tid')),
                  _mini(
                    Icons.badge_outlined,
                    'لصق Merchant IDs',
                    () => _pasteColumn('merchant'),
                  ),
                  _mini(
                    Icons.drive_file_rename_outline,
                    'لصق الأسامي',
                    () => _pasteColumn('name'),
                  ),
                  _mini(
                    Icons.add_location_alt_outlined,
                    'إضافة في مكان معين',
                    _addMachine,
                    filled: true,
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
              child: Row(
                children: [
                  Expanded(
                    child: w.Text(
                      '${nums.length} ماكينة • ${rowNames.length} وحدة • $offN احتياطي/واقفة'
                      '${learnedN > 0 ? ' • $learnedN للمراجعة' : ''}',
                      style: TextStyle(fontSize: kFsSm, color: cs.onSurfaceVariant),
                    ),
                  ),
                ],
              ),
            ),
            if (_warnings.isNotEmpty)
              Container(
                margin: const EdgeInsets.fromLTRB(8, 0, 8, 6),
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: _tintBg(context, kReviewTone, soft: true),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: _tintBorder(context, kReviewTone)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final t in _warnings.take(6))
                      w.Text('• $t', style: const TextStyle(fontSize: kFsSm)),
                    if (_warnings.length > 6)
                      w.Text(
                        '... و${_warnings.length - 6} تنبيه تاني',
                        style: const TextStyle(fontSize: kFsSm),
                      ),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: TextButton(
                        onPressed: () => setState(_warnings.clear),
                        child: const Text('تمام'),
                      ),
                    ),
                  ],
                ),
              ),
            Expanded(
              child: nums.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'القايمة فاضية. اعمل فحص أول أو الصق البيانات من فوق.',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
                      itemCount: nums.length,
                      itemBuilder: (_, i) => _machineTile(nums[i], fileOff, cs),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _machineTile(int n, Set<int> fileOff, ColorScheme cs) {
    final tid = numToTid[n]!;
    final info = terminals[tid]!;
    final st = machineStatus(tid, ignored);
    final learned = isLearnedTerminal(tid);
    final mid = merchantIdOfRow(info.excelRow);
    final col = _unitColor(info.excelRow);
    final stLine = switch (st) {
      'spare' => '♻️ احتياطي',
      'off' => fileOff.contains(n) ? '⛔ واقفة (من ignore.txt)' : '⛔ واقفة',
      _ => '',
    };
    final flag = isExtraTerminal(tid)
        ? (learned ? '🆕 اتسجلت لوحدها — اتأكد منها' : 'مضافة')
        : '';
    return Card(
      key: ValueKey(tid),
      margin: const EdgeInsets.symmetric(vertical: 3),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: col, width: 1.5),
      ),
      child: ListTile(
        onTap: () => _editMachine(tid),
        onLongPress: () => _rowMenu(tid),
        leading: CircleAvatar(
          backgroundColor: col,
          foregroundColor: Colors.white,
          child: w.Text('$n'),
        ),
        title: w.Text(
          tid,
          textDirection: TextDirection.ltr,
          style: TextStyle(
            fontWeight: FontWeight.bold,
            decoration: st == 'off' ? TextDecoration.lineThrough : null,
          ),
        ),
        subtitle: w.Text(
          '${info.unitName.isEmpty ? tr('من غير اسم') : info.unitName}'
          '${mid == null ? '' : '\nMerchant: $mid'}'
          '${stLine.isEmpty ? '' : '\n$stLine'}'
          '${flag.isEmpty ? '' : '\n$flag'}',
          style: const TextStyle(fontSize: kFsSm),
        ),
        isThreeLine: true,
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (learned)
              IconButton(
                tooltip: tr('تمام، سيب التنبيه'),
                icon: Icon(
                  Icons.check_circle_outline,
                  color: _tone(context, kReviewTone),
                ),
                onPressed: () => setState(() => confirmLearnedTerminal(tid)),
              ),
            IconButton(
              tooltip: tr('مسح'),
              icon: const Icon(Icons.delete_outline),
              onPressed: () => _onMachineMenu(tid, 'delete'),
            ),
          ],
        ),
      ),
    );
  }

  void _snack(String m, {SnackBarAction? action}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: w.Text(m), action: action),
    );
  }

  Future<void> _onMachineMenu(String tid, String v) async {
    if (v.startsWith('st:')) {
      final st = v.substring(3);
      setMachineStatus(tid, st);
      setState(() => ignored = loadIgnoredMachines());
      final n = terminals[tid]?.orderNum;
      if (st != 'off' && n != null && ignored.contains(n)) {
        _snack(
          'الماكينة دي واقفة من ملف ignore.txt في فولدر A2R@POS — امسح رقمها ($n) من الملف عشان تشتغل.',
        );
      }
      return;
    }
    if (v == 'edit') return _editMachine(tid);
    if (v == 'confirm') {
      setState(() => confirmLearnedTerminal(tid));
      return;
    }
    if (v == 'delete') {
      final info = terminals[tid];
      if (info == null) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: w.Text('امسح ${machineLabel(info.orderNum, info.unitName)}؟'),
          content: w.Text(
            'TID: $tid\n\nالماكينة هتتشال من القايمة ومش هتتسجل تاني لوحدها من الإيصالات. '
            'تقدر ترجّعها في أي وقت من ⋮ ← «الماكينات الممسوحة».\n\n'
            'لو ليها إيصالات في التقفيل الحالي، اعمل فحص جديد بعد المسح.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('إلغاء'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: Theme.of(c).colorScheme.error,
                foregroundColor: Theme.of(c).colorScheme.onError,
              ),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('امسح'),
            ),
          ],
        ),
      );
      if (ok != true) return;
      deleteTerminal(tid);
      setState(() => ignored = loadIgnoredMachines());
      _snack(
        '🗑 اتمسحت الماكينة $tid',
        action: SnackBarAction(
          label: 'رجّعها',
          onPressed: () => _restore(tid),
        ),
      );
    }
  }

  void _restore(String tid) {
    final n = restoreTerminal(tid);
    if (!mounted) return;
    setState(() => ignored = loadIgnoredMachines());
    if (n != null) _snack('↩️ رجعت الماكينة $tid (ماكينة $n)');
  }

  Future<void> _restoreAll() async {
    final all = deletedTerminalTids.toList();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: w.Text('ترجّع ${all.length} ماكينة ممسوحة؟'),
        content: w.Text(all.join('\n')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('رجّعهم'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    for (final t in all) {
      restoreTerminal(t);
    }
    if (!mounted) return;
    setState(() => ignored = loadIgnoredMachines());
    _snack('↩️ رجعت ${all.length} ماكينة');
  }

  Future<void> _export() async {
    final p = exportMachinesToExcel();
    if (p == null) {
      _snack('مقدرتش أعمل الملف. اتأكد من إذن الملفات.');
      return;
    }
    _snack(
      '📤 اتحفظ: $p',
      action: SnackBarAction(
        label: 'مشاركة',
        onPressed: () {
          Share.shareXFiles([XFile(p)], text: 'ماكينات A2R POS2');
        },
      ),
    );
  }

  Future<void> _import() async {
    final f = File(machinesXlsxPath);
    if (!f.existsSync()) {
      _snack(
        'حط ملف A2R_Machines.xlsx في فولدر A2R@POS ($baseDir) الأول. تقدر تعمله بـ «تصدير» وتعدّل فيه.',
      );
      return;
    }
    MachineImportPlan plan;
    try {
      plan = planMachinesImport(mxReadXlsx(f.readAsBytesSync()));
    } catch (e) {
      _snack('الملف مش مقروء: ${e.toString().split('\n').first}');
      return;
    }
    if (!mounted) return;
    final lines = machinesImportLines(plan);
    if (plan.ops.isEmpty) {
      await showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('مفيش حاجة هتتغير'),
          content: w.Text(
            [
              'ماكينات زي ما هي: ${plan.same}',
              if (plan.bad.isNotEmpty) '\nسطور اتجاهلت:',
              ...plan.bad.take(15),
            ].join('\n'),
          ),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('تمام'),
            ),
          ],
        ),
      );
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('استيراد الماكينات؟'),
        content: SingleChildScrollView(
          child: w.Text(
            [
              'إضافة: ${plan.count('add')} • تعديل: ${plan.count('update')} • رجوع: ${plan.count('restore')} • مسح: ${plan.count('delete')} • زي ما هي: ${plan.same}',
              '',
              ...lines.take(30),
              if (lines.length > 30) '... و${lines.length - 30} تانيين',
              if (plan.bad.isNotEmpty) '\nسطور هتتجاهل (${plan.bad.length}):',
              ...plan.bad.take(15),
              '',
              'أي ماكينة مش مكتوبة في الملف هتفضل زي ما هي.',
            ].join('\n'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('إلغاء'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('استورد'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    applyMachinesImport(plan);
    if (!mounted) return;
    setState(() => ignored = loadIgnoredMachines());
    _snack('📥 اتستورد: ${plan.ops.length} تغيير');
  }
}

// ───────────────────── التحديث من جوه التطبيق (GitHub Releases) ─────────────────────
// بيسأل GitHub عن آخر Release (tag = build-N) ويقارن N برقم البناء اللي جوه kAppVersion (1.4.0+N).
// مفيش تثبيت تلقائي: المستخدم بيدوس «حدّث» وبعدين «تثبيت» في شاشة النظام.
const String _updRepo = 'a2ra2r/A2R-POS2';
const String _updApkName = 'A2R-POS.apk';

class UpdInfo {
  const UpdInfo({
    required this.build,
    required this.tag,
    required this.label,
    required this.apkUrl,
    required this.pageUrl,
    this.size = 0,
  });
  final int build;
  final String tag;
  final String label;
  final String? apkUrl;
  final String pageUrl;
  final int size;
}

// رقم البناء من "1.4.0+57" → 57 (null لو مش معروف، زي النسخة التجريبية)
int? updLocalBuild(String v) {
  final m = RegExp(r'\+(\d+)\s*$').firstMatch(v.trim());
  return m == null ? null : int.tryParse(m.group(1)!);
}

// رقم البناء من tag زي "build-58" → 58
int? updTagBuild(String tag) {
  final m = RegExp(r'^build-(\d+)$').firstMatch(tag.trim());
  return m == null ? null : int.tryParse(m.group(1)!);
}

// true بس لو الـ Release أحدث من المتسطّب فعلاً
bool updIsNewer(String localVersion, String remoteTag) {
  final l = updLocalBuild(localVersion);
  final r = updTagBuild(remoteTag);
  if (l == null || r == null) return false;
  return r > l;
}

// "1.4.0+57" → "v1.4.0 (57)"
String updLocalLabel(String v) {
  final m = RegExp(r'^\s*([^+\s]+)\+(\d+)\s*$').firstMatch(v);
  return m == null ? v : 'v${m.group(1)} (${m.group(2)})';
}

// اسم الـ Release "A2R POS 1.4.0 (58)" → "v1.4.0 (58)"
String updRemoteLabel(String name, String tag) {
  final m = RegExp(r'(\d+(?:\.\d+)+)\s*\((\d+)\)').firstMatch(name);
  if (m != null) return 'v${m.group(1)} (${m.group(2)})';
  final b = updTagBuild(tag);
  return b == null ? tag : 'build $b';
}

UpdInfo? updParseRelease(Map<String, dynamic> j) {
  final tag = (j['tag_name'] ?? '').toString();
  final b = updTagBuild(tag);
  if (b == null) return null;
  String? apk;
  int size = 0;
  final assets = j['assets'];
  if (assets is List) {
    for (final a in assets) {
      if (a is! Map) continue;
      final n = (a['name'] ?? '').toString();
      final u = (a['browser_download_url'] ?? '').toString();
      if (!n.toLowerCase().endsWith('.apk') || u.isEmpty) continue;
      if (apk == null || n == _updApkName) {
        apk = u;
        size = (a['size'] is int) ? a['size'] as int : 0;
      }
    }
  }
  return UpdInfo(
    build: b,
    tag: tag,
    label: updRemoteLabel((j['name'] ?? '').toString(), tag),
    apkUrl: apk,
    pageUrl: (j['html_url'] ?? 'https://github.com/$_updRepo/releases/latest')
        .toString(),
    size: size,
  );
}

// طلب واحد بس (API)، ولو فشل (rate limit مثلاً) نقرا تحويلة صفحة releases/latest
Future<UpdInfo?> updFetchLatest() async {
  final hc = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  hc.userAgent = 'A2R-POS-updater';
  try {
    try {
      final rq = await hc.getUrl(
        Uri.parse('https://api.github.com/repos/$_updRepo/releases/latest'),
      );
      rq.headers.set('Accept', 'application/vnd.github+json');
      final rs = await rq.close().timeout(const Duration(seconds: 20));
      final body = await rs
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 20));
      if (rs.statusCode == 200) {
        final j = jsonDecode(body);
        if (j is Map<String, dynamic>) return updParseRelease(j);
      }
    } catch (_) {}
    // بديل: https://github.com/<repo>/releases/latest → .../releases/tag/build-N
    final rq = await hc.getUrl(
      Uri.parse('https://github.com/$_updRepo/releases/latest'),
    );
    rq.followRedirects = false;
    final rs = await rq.close().timeout(const Duration(seconds: 20));
    final loc = rs.headers.value(HttpHeaders.locationHeader) ?? '';
    try {
      await rs.drain<void>();
    } catch (_) {}
    final m = RegExp(r'/releases/tag/([^/?#]+)').firstMatch(loc);
    if (m == null) return null;
    final tag = Uri.decodeComponent(m.group(1)!);
    final b = updTagBuild(tag);
    if (b == null) return null;
    return UpdInfo(
      build: b,
      tag: tag,
      label: 'build $b',
      apkUrl:
          'https://github.com/$_updRepo/releases/download/$tag/$_updApkName',
      pageUrl: 'https://github.com/$_updRepo/releases/tag/$tag',
    );
  } catch (_) {
    return null;
  } finally {
    hc.close(force: true);
  }
}

DateTime? _updLastCheck;
bool _updSkipped = false; // «بعدين» = منسألش تاني لحد ما التطبيق يتفتح من جديد
bool _updDialogOpen = false;

// ── حفظ تحميل التحديث واستكماله ──
// الملف بينزل باسم فيه رقم البناء في Download (ظاهر في مدير الملفات)،
// وأثناء التنزيل آخره .part. الحالة بتتحفظ في SharedPreferences، فالخروج
// والدخول أو وقف النت ما بيضيّعش اللي نزل: الكامل يتعرض «تثبيت» على طول،
// والناقص «استكمال التحميل X%» وبيكمّل بـ HTTP Range من آخر بايت.
const String _updStateKey = 'upd_dl_state';

class _UpdSaved {
  const _UpdSaved(this.info, this.path, this.got, this.complete);
  final UpdInfo info;
  final String path; // مسار الملف (.part وهو ناقص، .apk وهو كامل)
  final int got;
  final bool complete;
  double get frac =>
      info.size > 0 ? (got / info.size).clamp(0.0, 1.0) : 0.0;
}

String _updFileName(int build) => 'A2R-POS-build$build.apk';

Future<void> _updSaveState(_UpdSaved s) async {
  try {
    final p = await SharedPreferences.getInstance();
    await p.setString(
      _updStateKey,
      jsonEncode({
        'build': s.info.build,
        'tag': s.info.tag,
        'label': s.info.label,
        'url': s.info.apkUrl,
        'page': s.info.pageUrl,
        'size': s.info.size,
        'path': s.path,
        'got': s.got,
        'complete': s.complete,
      }),
    );
  } catch (_) {}
}

Future<void> _updClearState({bool deleteFile = false}) async {
  try {
    final p = await SharedPreferences.getInstance();
    if (deleteFile) {
      final raw = p.getString(_updStateKey);
      if (raw != null) {
        final j = jsonDecode(raw);
        if (j is Map && j['path'] is String) {
          try {
            File(j['path'] as String).deleteSync();
          } catch (_) {}
        }
      }
    }
    await p.remove(_updStateKey);
  } catch (_) {}
}

// الحالة المحفوظة لو لسه صالحة: أحدث من المتسطّب والملف موجود فعلاً.
// لو النسخة اتثبتت خلاص أو الملف اتمسح يدويًا، الحالة بتتنضّف.
Future<_UpdSaved?> _updLoadSaved() async {
  try {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString(_updStateKey);
    if (raw == null) return null;
    final j = jsonDecode(raw);
    if (j is! Map) return null;
    final build = (j['build'] as num?)?.toInt() ?? 0;
    final local = updLocalBuild(kAppVersion);
    if (build <= 0 || (local != null && build <= local)) {
      await _updClearState(deleteFile: true);
      return null;
    }
    final path = (j['path'] ?? '').toString();
    final f = File(path);
    if (path.isEmpty || !f.existsSync()) {
      await _updClearState();
      return null;
    }
    final size = (j['size'] as num?)?.toInt() ?? 0;
    final onDisk = f.lengthSync();
    final complete = j['complete'] == true &&
        !path.endsWith('.part') &&
        (size <= 0 || onDisk == size);
    return _UpdSaved(
      UpdInfo(
        build: build,
        tag: (j['tag'] ?? 'build-$build').toString(),
        label: (j['label'] ?? 'build $build').toString(),
        apkUrl: (j['url'] ?? '').toString().isEmpty
            ? null
            : (j['url'] as String),
        pageUrl: (j['page'] ?? '').toString(),
        size: size,
      ),
      path,
      complete ? onDisk : onDisk,
      complete,
    );
  } catch (_) {
    return null;
  }
}

// مكان التنزيل: Download العام لو الكتابة نافعة، وإلا فولدر التطبيق، وإلا الكاش.
Future<String> _updDownloadDir() async {
  for (final d in ['$root/Download', '$baseDir/updates']) {
    try {
      final dir = Directory(d);
      if (!dir.existsSync()) dir.createSync(recursive: true);
      final probe = File('$d/.a2r_upd_probe');
      probe.writeAsStringSync('1');
      probe.deleteSync();
      return d;
    } catch (_) {}
  }
  final cache = await _chan.invokeMethod<String>('updCacheDir');
  if (cache == null || cache.isEmpty) throw 'no dir';
  return cache;
}

// تلقائي: أول ما التطبيق يفتح، وبعدها مرة كل ~6 ساعات بالكتير وهو مفتوح.
// لو في تحميل محفوظ (كامل أو ناقص) بيتعرض حتى لو GitHub مش واصل.
Future<void> updAutoCheck(BuildContext context) async {
  if (_updSkipped || _updDialogOpen) return;
  if (updLocalBuild(kAppVersion) == null) return;
  final now = DateTime.now();
  if (_updLastCheck != null &&
      now.difference(_updLastCheck!) < const Duration(hours: 6)) {
    return;
  }
  _updLastCheck = now;
  final saved = await _updLoadSaved();
  final info = await updFetchLatest();
  if (!context.mounted) return;
  UpdInfo? offer;
  _UpdSaved? offerSaved;
  if (info != null && info.apkUrl != null && updIsNewer(kAppVersion, info.tag)) {
    if (saved != null && saved.info.build > info.build) {
      offer = saved.info;
      offerSaved = saved;
    } else {
      if (saved != null && saved.info.build < info.build) {
        await _updClearState(deleteFile: true); // نسخة أحدث: القديمة تتمسح
      } else {
        offerSaved = saved;
      }
      offer = info;
    }
  } else if (saved != null) {
    offer = saved.info; // مفيش نت: اللي نازل/الناقص يتعرض برضو
    offerSaved = saved;
  }
  if (offer == null) return;
  final offerInfo = offer;
  // مانقاطعش شغل: لو الفحص الشامل شغال نستنى لحد ما يخلص
  if (chainStep.value != 0) {
    void l() {
      if (chainStep.value != 0) return;
      chainStep.removeListener(l);
      if (context.mounted && !_updSkipped) {
        _updOffer(context, offerInfo, offerSaved);
      }
    }

    chainStep.addListener(l);
    return;
  }
  if (!context.mounted) return;
  await _updOffer(context, offerInfo, offerSaved);
}

// يدوي من قايمة ⋮ «دوّر على تحديث»
Future<void> updManualCheck(BuildContext context) async {
  final ar = appSettings.isAr;
  final m = ScaffoldMessenger.maybeOf(context);
  m?.showSnackBar(
    SnackBar(
      content: w.Text(ar ? 'بدوّر على تحديث…' : 'Checking for update…'),
      duration: const Duration(seconds: 2),
    ),
  );
  _updLastCheck = DateTime.now();
  final saved = await _updLoadSaved();
  final info = await updFetchLatest();
  if (!context.mounted) return;
  m?.hideCurrentSnackBar();
  final cur = updLocalLabel(kAppVersion);
  if (info == null) {
    if (saved != null) {
      _updSkipped = false;
      await _updOffer(context, saved.info, saved);
      return;
    }
    m?.showSnackBar(
      SnackBar(
        content: w.Text(
          ar
              ? 'مقدرتش أوصل لـ GitHub دلوقتي، جرّب تاني بعد شوية'
              : 'Could not reach GitHub, try again later',
        ),
      ),
    );
    return;
  }
  if (!updIsNewer(kAppVersion, info.tag) || info.apkUrl == null) {
    if (saved != null && saved.info.build > info.build) {
      _updSkipped = false;
      await _updOffer(context, saved.info, saved);
      return;
    }
    m?.showSnackBar(
      SnackBar(
        content: w.Text(
          updLocalBuild(kAppVersion) == null
              ? (ar
                    ? 'النسخة دي تجريبية (من غير رقم بناء) — آخر نسخة ${info.label}'
                    : 'Test build (no build number) — latest is ${info.label}')
              : (ar
                    ? 'إنت على آخر نسخة $cur'
                    : 'You are on the latest version $cur'),
        ),
      ),
    );
    return;
  }
  _updSkipped = false;
  if (saved != null && saved.info.build < info.build) {
    await _updClearState(deleteFile: true);
    if (!context.mounted) return;
    await _updOffer(context, info, null);
  } else {
    await _updOffer(context, info, saved);
  }
}

Future<void> _updOffer(
  BuildContext context,
  UpdInfo info, [
  _UpdSaved? saved,
]) async {
  if (_updDialogOpen) return;
  _updDialogOpen = true;
  final ar = appSettings.isAr;
  final complete = saved?.complete ?? false;
  final pct = ((saved?.frac ?? 0) * 100).toStringAsFixed(0);
  bool? go;
  try {
    go = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: w.Text(
          ar
              ? 'في تحديث جديد ${info.label} — حدّث دلوقتي'
              : 'New update ${info.label} — update now',
        ),
        content: w.Text(
          ar
              ? 'النسخة اللي عندك ${updLocalLabel(kAppVersion)}.\nبياناتك مش هتتمسح.'
                    '${complete ? '\nالتحديث نازل عندك خلاص، دوس «تثبيت».' : saved != null ? '\nالتحميل وقف عند $pct%، هيكمّل من مكانه.' : ''}'
              : 'Installed: ${updLocalLabel(kAppVersion)}.\nYour data stays.'
                    '${complete ? '\nAlready downloaded — tap Install.' : saved != null ? '\nDownload stopped at $pct%, it will resume.' : ''}',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: w.Text(ar ? 'بعدين' : 'Later'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: w.Text(
              ar
                  ? (complete
                        ? 'تثبيت'
                        : saved != null
                        ? 'استكمال التحميل $pct%'
                        : 'حدّث')
                  : (complete
                        ? 'Install'
                        : saved != null
                        ? 'Resume download $pct%'
                        : 'Update'),
            ),
          ),
        ],
      ),
    );
  } finally {
    _updDialogOpen = false;
  }
  if (go != true) {
    _updSkipped = true;
    return;
  }
  if (!context.mounted) return;
  await _updDownloadAndInstall(context, info, saved);
}

Future<void> _updOpenInBrowser(UpdInfo info) async {
  try {
    await _chan.invokeMethod('updOpenUrl', {
      'url': info.apkUrl ?? info.pageUrl,
    });
  } catch (_) {}
}

// بيستنى لحد ما المستخدم يرجع للتطبيق (بعد صفحة «مصادر غير معروفة»)
Future<void> _updWaitResume() {
  final c = Completer<void>();
  late final AppLifecycleListener l;
  l = AppLifecycleListener(
    onResume: () {
      if (!c.isCompleted) c.complete();
      l.dispose();
    },
  );
  return c.future.timeout(
    const Duration(minutes: 5),
    onTimeout: () => l.dispose(),
  );
}

Future<void> _updInstallFile(
  BuildContext context,
  UpdInfo info,
  String path,
) async {
  final ar = appSettings.isAr;
  try {
    var can = await _chan.invokeMethod<bool>('updCanInstall') ?? true;
    if (!can) {
      if (context.mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: w.Text(
              ar
                  ? 'فعّل «السماح من المصدر ده» وارجع للتطبيق'
                  : 'Allow installs from this source, then come back',
            ),
            duration: const Duration(seconds: 6),
          ),
        );
      }
      await _chan.invokeMethod('updOpenUnknownSources');
      await _updWaitResume();
      can = await _chan.invokeMethod<bool>('updCanInstall') ?? true;
      if (!can) return;
    }
    // المثبّت بيشتغل من الكاش بمزوّد الملفات؛ الأصل بيفضل في Download.
    var installPath = path;
    try {
      final cache = await _chan.invokeMethod<String>('updCacheDir');
      if (cache != null && cache.isNotEmpty && !path.startsWith(cache)) {
        final dst = File('$cache/a2r_update.apk');
        await File(path).copy(dst.path);
        installPath = dst.path;
      }
    } catch (_) {}
    await _chan.invokeMethod('updInstall', {'path': installPath});
  } catch (_) {
    await _updOpenInBrowser(info);
  }
}

Future<void> _updDownloadAndInstall(
  BuildContext context,
  UpdInfo info, [
  _UpdSaved? saved,
]) async {
  final ar = appSettings.isAr;
  // كامل ونازل: تثبيت على طول من غير أي تنزيل.
  if (saved != null && saved.complete) {
    await _updInstallFile(context, info, saved.path);
    return;
  }
  if (info.apkUrl == null) {
    await _updOpenInBrowser(info);
    return;
  }
  final progress = ValueNotifier<double>(saved?.frac ?? -1);
  var cancelled = false;
  HttpClient? hc;
  final nav = Navigator.of(context);
  showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => PopScope(
      canPop: false,
      child: AlertDialog(
        title: w.Text(ar ? 'بنزّل التحديث…' : 'Downloading update…'),
        content: ValueListenableBuilder<double>(
          valueListenable: progress,
          builder: (_, p, child) => Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              LinearProgressIndicator(value: p < 0 ? null : p),
              const SizedBox(height: 8),
              w.Text(p < 0 ? '…' : '${(p * 100).toStringAsFixed(0)}%'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              cancelled = true;
              hc?.close(force: true);
              Navigator.pop(ctx);
            },
            child: w.Text(ar ? 'وقف واستكمل بعدين' : 'Pause, resume later'),
          ),
        ],
      ),
    ),
  );
  String? path;
  var got = 0;
  var total = info.size;
  try {
    final dir = await _updDownloadDir();
    final part = File('$dir/${_updFileName(info.build)}.part');
    final done = File('$dir/${_updFileName(info.build)}');
    if (done.existsSync() && (total <= 0 || done.lengthSync() == total)) {
      path = done.path;
      got = done.lengthSync();
      total = got;
      await _updSaveState(_UpdSaved(info, path, got, true));
    } else {
      if (part.existsSync()) got = part.lengthSync();
      if (total > 0 && got > total) {
        part.deleteSync();
        got = 0;
      }
      hc = HttpClient()..connectionTimeout = const Duration(seconds: 20);
      hc.userAgent = 'A2R-POS-updater';
      var rq = await hc.getUrl(Uri.parse(info.apkUrl!));
      if (got > 0) rq.headers.set(HttpHeaders.rangeHeader, 'bytes=$got-');
      var rs = await rq.close();
      if (rs.statusCode == 416 && total > 0 && got == total) {
        await rs.drain<void>();
      } else {
        if (rs.statusCode == 200 && got > 0) {
          got = 0; // السيرفر تجاهل Range: نبدأ الملف ده من الأول
        } else if (rs.statusCode != 200 && rs.statusCode != 206) {
          throw 'http ${rs.statusCode}';
        }
        if (rs.statusCode == 206) {
          final cr = rs.headers.value(HttpHeaders.contentRangeHeader) ?? '';
          final m = RegExp(r'bytes (\d+)-(\d+)/(\d+)').firstMatch(cr);
          if (m == null || int.parse(m.group(1)!) != got) {
            await rs.drain<void>();
            got = 0;
            rq = await hc.getUrl(Uri.parse(info.apkUrl!));
            rs = await rq.close();
            if (rs.statusCode != 200) throw 'http ${rs.statusCode}';
          } else {
            total = int.parse(m.group(3)!);
          }
        } else if (rs.contentLength > 0) {
          total = rs.contentLength;
        }
        final sink = part.openWrite(
          mode: got > 0 ? FileMode.append : FileMode.write,
        );
        var sinceSave = 0;
        try {
          await for (final chunk in rs) {
            if (cancelled) break;
            sink.add(chunk);
            got += chunk.length;
            sinceSave += chunk.length;
            if (total > 0) progress.value = (got / total).clamp(0.0, 1.0);
            if (sinceSave >= 256 * 1024) {
              sinceSave = 0;
              await sink.flush();
              await _updSaveState(
                _UpdSaved(
                  UpdInfo(
                    build: info.build,
                    tag: info.tag,
                    label: info.label,
                    apkUrl: info.apkUrl,
                    pageUrl: info.pageUrl,
                    size: total,
                  ),
                  part.path,
                  got,
                  false,
                ),
              );
            }
          }
        } finally {
          await sink.close();
        }
      }
      if (cancelled) {
        await _updSaveState(
          _UpdSaved(
            UpdInfo(
              build: info.build,
              tag: info.tag,
              label: info.label,
              apkUrl: info.apkUrl,
              pageUrl: info.pageUrl,
              size: total,
            ),
            part.path,
            got,
            false,
          ),
        );
        return;
      }
      if (total > 0 && got != total) {
        await _updSaveState(
          _UpdSaved(
            UpdInfo(
              build: info.build,
              tag: info.tag,
              label: info.label,
              apkUrl: info.apkUrl,
              pageUrl: info.pageUrl,
              size: total,
            ),
            part.path,
            got,
            false,
          ),
        );
        throw 'size';
      }
      if (done.existsSync()) done.deleteSync();
      part.renameSync(done.path);
      path = done.path;
      await _updSaveState(
        _UpdSaved(
          UpdInfo(
            build: info.build,
            tag: info.tag,
            label: info.label,
            apkUrl: info.apkUrl,
            pageUrl: info.pageUrl,
            size: total > 0 ? total : got,
          ),
          path,
          got,
          true,
        ),
      );
    }
    final raf = File(path).openSync();
    final head = raf.readSync(2);
    raf.closeSync();
    if (head.length < 2 || head[0] != 0x50 || head[1] != 0x4B) {
      await _updClearState(deleteFile: true);
      throw 'not apk';
    }
  } catch (_) {
    path = null;
  } finally {
    hc?.close(force: true);
    if (!cancelled && nav.mounted) nav.pop();
  }
  if (cancelled) return;
  if (path == null) {
    final m = context.mounted ? ScaffoldMessenger.maybeOf(context) : null;
    if (got > 0 && total > 0) {
      // نزل جزء: اللي نزل محفوظ، الاستكمال من مكانه — مش متصفح.
      m?.showSnackBar(
        SnackBar(
          content: w.Text(
            ar
                ? 'التحميل وقف عند ${(got / total * 100).toStringAsFixed(0)}% — دوس «دوّر على تحديث» وهيكمّل من مكانه'
                : 'Download stopped at ${(got / total * 100).toStringAsFixed(0)}% — it will resume where it stopped',
          ),
        ),
      );
      return;
    }
    m?.showSnackBar(
      SnackBar(
        content: w.Text(
          ar
              ? 'التنزيل من جوه التطبيق مانفعش، هفتحلك اللينك في المتصفح'
              : 'In-app download failed, opening the link in the browser',
        ),
      ),
    );
    await _updOpenInBrowser(info);
    return;
  }
  if (!context.mounted) return;
  await _updInstallFile(context, info, path);
}
