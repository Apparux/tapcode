// 原生字型驗收：系統字型仍由 iOS／macOS 提供，打包字型的四個字重能混合 CFF／TrueType 正常繪製。
// flutter test integration_test/font_rendering_test.dart -d <iOS 模擬器或 macos>
// FONT_SHOT 標記供外部截圖腳本儲存原生畫面。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart' show GlobalWidgetsLocalizations;
import 'package:cupertino_ui/cupertino_ui.dart' show GlobalCupertinoLocalizations;
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  for (final brightness in Brightness.values) {
    testWidgets('原生系統字與打包字型 ${brightness.name}', (tester) async {
      expect(systemFontsUsable, isTrue);
      expect(faceFor('system', system: systemFontsUsable), TapFaces.appleSans);
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(brightness: brightness),
          locale: const Locale('zh', 'SG'),
          supportedLocales: const [Locale('zh', 'SG')],
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: RepaintBoundary(
            key: const ValueKey('font-snapshot'),
            child: UiScale(
              touch: true,
              size: 13,
              child: TapThemeScope(
                brightness: brightness,
                child: Builder(
                  builder: (context) {
                    final c = TapTheme.colorsOf(context);
                    return ColoredBox(
                      color: c.bg,
                      child: SafeArea(
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: SingleChildScrollView(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final system in [true, false]) ...[
                                  Text(system ? '原生系统字体' : '打包字体', style: TapFaces.appleSans.style(16, color: c.fg)),
                                  const SizedBox(height: 12),
                                  for (final weight in [
                                    FontWeight.w400,
                                    FontWeight.w500,
                                    FontWeight.w600,
                                    FontWeight.w700,
                                  ])
                                    SizedBox(
                                      height: 68,
                                      child: Text(
                                        '设置 工作目录 供应商，继续输入\nSettings Workspace 012345',
                                        style: faceFor(
                                          'system',
                                          system: system,
                                        ).style(14, height: 22, weight: weight, color: c.fg),
                                      ),
                                    ),
                                  const SizedBox(height: 16),
                                ],
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('设置 工作目录 供应商，继续输入\nSettings Workspace 012345'), findsNWidgets(8));
      // SSH 無法擷取 Mac 桌面；由 App 儲存實際繪製的內容，驗收原生字型時不依賴螢幕是否在前景。
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('font-snapshot')));
      final image = await boundary.toImage(pixelRatio: tester.view.devicePixelRatio);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      final file = File('${Directory.systemTemp.path}/tap-fonts-${Platform.operatingSystem}-${brightness.name}.png');
      await file.writeAsBytes(png!.buffer.asUint8List());
      image.dispose();
      debugPrint('FONT_FILE ${file.path}');
      debugPrint('FONT_SHOT ${brightness.name}');
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpWidget(const SizedBox());
    });
  }
}
