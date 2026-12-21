import 'dart:io';
import 'dart:ui' as ui;

import 'package:baocode/models/model_providers.dart';
import 'package:baocode/platform/data_dir.dart';
import 'package:baocode/settings/pages/models_page.dart';
import 'package:baocode/settings/user_settings.dart';
import 'package:baocode/l10n/l10n.dart';
import 'package:baocode/theme/app_theme.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Chinese model settings on desktop with local-only temp data', (
    tester,
  ) async {
    final dir = Directory(Platform.environment['QA_ROOT']!)
        .createTempSync('screen-');
    final screens = Directory(Platform.environment['QA_RESULTS']!)
        .createTempSync('screen-');
    print('screens ${screens.path}');
    if (Platform.environment['QA_INSTALLED'] case final String prior?) {
      final old=Directory('$prior/model-plugins');
      for (final e in old.listSync(recursive:true,followLinks:false)) {
        final path='${dir.path}${e.path.substring(prior.length)}';
        if (e is Directory) Directory(path).createSync(recursive:true);
        if (e is File) e.copySync(path);
      }
    }
    DataDirectory.current = DataDirectory(dir.path);
    final files = SettingsFiles(DataDirectory.current);
    SettingsFiles.instance = files;
    await tester.runAsync(() async {
      await files.settings.load();
      final bytes = ByteData.sublistView(
        await File('/mnt/c/Windows/Fonts/msyh.ttc').readAsBytes(),
      );
      for (final family in [
        'Segoe UI',
        'Roboto',
        'Ahem',
        'FlutterTest',
        'Microsoft YaHei',
        'monospace',
        'sans-serif',
      ]) {
        await (FontLoader(family)..addFont(Future.value(bytes))).load();
      }
      await (FontLoader(
        'codicon',
      )..addFont(rootBundle.load('assets/codicons/codicon.ttf'))).load();
      await (FontLoader(
        'MaterialIcons',
      )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load();
    });
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(780, 1170);
    final key = GlobalKey();
    try {
      final providers = ModelProviders.memory();
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme().copyWith(
            textTheme: buildAppTheme().textTheme.apply(
              fontFamily: 'Microsoft YaHei',
            ),
          ),
          locale: const Locale('zh'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            backgroundColor: AppColors.code,
            body: RepaintBoundary(
              key: key,
              child: ModelsSettingsPage(
                providers: providers,
                featured: Future.value(const []),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final fold = find.textContaining('社区模型插件');
      expect(fold, findsWidgets);
      await tester.ensureVisible(fold.first);
      await tester.tap(fold.first);
      await tester.pump();
      for (var i=0; i<120 && find.textContaining('正在读取本地插件状态').evaluate().isNotEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.textContaining('正在读取本地插件状态'),findsNothing);
      if(Platform.environment.containsKey('QA_INSTALLED')) {
        expect(find.text('0.2.108'), findsOneWidget);
        expect(find.text('锁定当前版本'),findsOneWidget);
      } else { expect(find.text('安装 0.2.109'), findsOneWidget); }
      for (final w in [780, 410]) {
        tester.view.physicalSize = Size(w.toDouble(), w > 500 ? 990 : 1400);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final rb =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await tester.runAsync(() async {
          final image = await (rb.debugLayer! as OffsetLayer).toImage(
            Offset.zero & rb.size,
            pixelRatio: 1.25,
          );
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          File('${screens.path}/zh-$w.png')
              .writeAsBytesSync(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
      expect(providers.providers, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
      tester.view.reset();
    }
  });
}
