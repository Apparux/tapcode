// Android 用戶端階段 1B 平台分支測試：中文輸入法建議設定、User-Agent 與裝置名稱、系統列透明樣式與 edge-to-edge、
// 匯出圖片提示、系統通知說明與 AndroidOptions(resetOnError: false)。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/pairing.dart' show deviceName;
import 'package:tap_code/logic/code_search.dart' show CodeQuery;
import 'package:tap_code/logic/devices.dart' show describeAgent;
import 'package:tap_code/main.dart' show configureSystemUi;
import 'package:tap_code/pages/export_sheet.dart' show exportCopyPngMessage;
import 'package:tap_code/platform/native.dart' show nativeUserAgentFor;
import 'package:tap_code/platform/platform.dart' show ImageCopy;
import 'package:tap_code/platform/text_input.dart';
import 'package:tap_code/state/servers.dart' show KeychainStore;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/code_editor_view.dart' show CodeLook;
import 'package:tap_code/ui/code_search_panel.dart';
import 'package:tap_code/ui/controls.dart';
import 'package:tap_code/ui/dark_screen.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'settings_test.dart' show open, tapText;

Widget _wrap(Widget child, {bool dark = false}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  home: TapThemeScope(
    brightness: dark ? Brightness.dark : Brightness.light,
    child: UiScale(
      touch: true,
      child: Scaffold(body: Center(child: child)),
    ),
  ),
);

void main() {
  group('中文輸入建議（platformEnableSuggestions）', () {
    test('僅 Android 原生一般欄位開啟建議，其他平台與英文專用欄位維持關閉', () {
      expect(platformEnableSuggestions(platform: TargetPlatform.android), isTrue);
      expect(platformEnableSuggestions(platform: TargetPlatform.iOS), isFalse);
      expect(platformEnableSuggestions(platform: TargetPlatform.macOS), isFalse);
      expect(platformEnableSuggestions(platform: TargetPlatform.windows), isFalse);
      expect(platformEnableSuggestions(platform: TargetPlatform.linux), isFalse);

      // 英文／數字／網址／密碼專用欄位在 Android 上同樣關閉建議。
      expect(platformEnableSuggestions(platform: TargetPlatform.android, asciiOnly: true), isFalse);
      expect(platformEnableSuggestions(platform: TargetPlatform.android, keyboard: TextInputType.url), isFalse);
      expect(platformEnableSuggestions(platform: TargetPlatform.android, keyboard: TextInputType.number), isFalse);
      expect(
        platformEnableSuggestions(platform: TargetPlatform.android, keyboard: TextInputType.visiblePassword),
        isFalse,
      );
    });

    testWidgets('FieldBox 依 debugDefaultTargetPlatformOverride 決定 enableSuggestions，並保留 autocorrect: false', (
      tester,
    ) async {
      final prev = debugDefaultTargetPlatformOverride;
      addTearDown(() => debugDefaultTargetPlatformOverride = prev);

      final textCtrl = TextEditingController();
      final urlCtrl = TextEditingController();
      final secretCtrl = MaskedController();
      final codeCtrl = TextEditingController();
      final f1 = FocusNode();
      final f2 = FocusNode();
      final f3 = FocusNode();
      final f4 = FocusNode();
      addTearDown(() {
        textCtrl.dispose();
        urlCtrl.dispose();
        secretCtrl.dispose();
        codeCtrl.dispose();
        f1.dispose();
        f2.dispose();
        f3.dispose();
        f4.dispose();
      });

      Widget buildFields() => _wrap(
        Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            FieldBox(key: const ValueKey('name'), controller: textCtrl, focus: f1, placeholder: '团队名称'),
            FieldBox(
              key: const ValueKey('url'),
              controller: urlCtrl,
              focus: f2,
              keyboard: TextInputType.url,
              placeholder: 'https://example.com',
            ),
            FieldBox(key: const ValueKey('secret'), controller: secretCtrl, focus: f3, placeholder: '访问凭据'),
            FieldBox(key: const ValueKey('code'), controller: codeCtrl, focus: f4, upper: true, placeholder: '配对码'),
          ],
        ),
      );

      CupertinoTextField fieldOf(String key) => tester.widget<CupertinoTextField>(
        find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(CupertinoTextField)),
      );

      // Android：一般欄位啟用建議讓 Gboard 可打中文；URL、MaskedController 憑據、大寫配對碼維持關閉。
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await tester.pumpWidget(buildFields());
      expect(fieldOf('name').enableSuggestions, isTrue);
      expect(fieldOf('name').autocorrect, isFalse);
      expect(fieldOf('url').enableSuggestions, isFalse);
      expect(fieldOf('secret').enableSuggestions, isFalse);
      expect(fieldOf('code').enableSuggestions, isFalse);

      // iOS／macOS／Windows：一般欄位維持關閉建議（與原本行為一致）。
      for (final other in [TargetPlatform.iOS, TargetPlatform.macOS, TargetPlatform.windows]) {
        debugDefaultTargetPlatformOverride = other;
        await tester.pumpWidget(buildFields());
        expect(fieldOf('name').enableSuggestions, isFalse, reason: '$other 上一般欄位應維持關閉建議');
        expect(fieldOf('name').autocorrect, isFalse);
      }
    });

    testWidgets('搜尋列（CodeSearchPanel）在 Android 啟用建議、在 iOS 關閉建議', (tester) async {
      final prev = debugDefaultTargetPlatformOverride;
      addTearDown(() => debugDefaultTargetPlatformOverride = prev);

      final qFocus = FocusNode();
      addTearDown(qFocus.dispose);

      Widget buildPanel() => _wrap(
        CodeSearchPanel(
          query: const CodeQuery(),
          focusNode: qFocus,
          request: 0,
          readOnly: true,
          look: CodeLook(
            style: TapText.mono(13, color: TapColors.light.fg),
            k: 1,
            colors: TapColors.light,
          ),
          onQuery: (_) {},
          onNext: () {},
          onPrevious: () {},
          onReplace: () {},
          onReplaceAll: () {},
          onClose: () {},
        ),
      );

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await tester.pumpWidget(buildPanel());
      expect(tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).enableSuggestions, isTrue);

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await tester.pumpWidget(buildPanel());
      expect(tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).enableSuggestions, isFalse);
    });
  });

  group('User-Agent 與裝置名稱', () {
    test('nativeUserAgentFor 對 android 回傳大寫 Android，describeAgent 正確識別不落入未知設備', () {
      final ua = nativeUserAgentFor('android');
      expect(ua, 'Tap-Code-App/0.1.0 (Android)');
      final info = describeAgent(ua);
      expect(info.device, 'Android');
      expect(info.kind, 'tablet');
    });

    test('deviceName 依平台回傳 Android · Tap-Code 应用，iOS／macOS／Windows 維持原樣', () {
      expect(deviceName(phone: true, platform: TargetPlatform.android), 'Android · Tap-Code 应用');
      expect(deviceName(phone: false, platform: TargetPlatform.android), 'Android · Tap-Code 应用');
      expect(deviceName(phone: true, platform: TargetPlatform.iOS), 'iPhone · Tap-Code 应用');
      expect(deviceName(phone: false, platform: TargetPlatform.macOS), 'Mac · Tap-Code 应用');
      expect(deviceName(phone: false, platform: TargetPlatform.windows), 'Windows · Tap-Code 应用');

      final prev = debugDefaultTargetPlatformOverride;
      addTearDown(() => debugDefaultTargetPlatformOverride = prev);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(deviceName(phone: true), 'Android · Tap-Code 应用');
      expect(deviceName(phone: false), 'Android · Tap-Code 应用');
    });
  });

  group('系統列樣式與 edge-to-edge', () {
    test('Android 系統列為透明狀態列與透明導覽列，圖示明暗隨主題切換；其他平台維持原樣', () {
      final lightAndroid = systemOverlayStyle(dark: false, platform: TargetPlatform.android);
      expect(lightAndroid.statusBarColor, const Color(0x00000000));
      expect(lightAndroid.statusBarIconBrightness, Brightness.dark);
      expect(lightAndroid.systemNavigationBarColor, const Color(0x00000000));
      expect(lightAndroid.systemNavigationBarIconBrightness, Brightness.dark);
      expect(lightAndroid.systemNavigationBarContrastEnforced, isFalse);

      final darkAndroid = systemOverlayStyle(dark: true, platform: TargetPlatform.android);
      expect(darkAndroid.statusBarColor, const Color(0x00000000));
      expect(darkAndroid.statusBarIconBrightness, Brightness.light);
      expect(darkAndroid.systemNavigationBarColor, const Color(0x00000000));
      expect(darkAndroid.systemNavigationBarIconBrightness, Brightness.light);
      expect(darkAndroid.systemNavigationBarContrastEnforced, isFalse);

      expect(systemOverlayStyle(dark: false, platform: TargetPlatform.iOS), SystemUiOverlayStyle.dark);
      expect(systemOverlayStyle(dark: true, platform: TargetPlatform.iOS), SystemUiOverlayStyle.light);
    });

    testWidgets('DarkScreen 在 Android 上使用透明深色系統列樣式', (tester) async {
      final prev = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = prev);

      await tester.pumpWidget(
        const Directionality(
          textDirection: TextDirection.ltr,
          child: DarkScreen(child: SizedBox()),
        ),
      );
      final region = tester.widget<AnnotatedRegion<SystemUiOverlayStyle>>(
        find.byType(AnnotatedRegion<SystemUiOverlayStyle>),
      );
      expect(region.value.systemNavigationBarColor, const Color(0x00000000));
      expect(region.value.systemNavigationBarIconBrightness, Brightness.light);
    });

    testWidgets('configureSystemUi 僅在 Android 啟用 SystemUiMode.edgeToEdge', (tester) async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          calls.add(call);
          return null;
        },
      );
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });

      await configureSystemUi(platform: TargetPlatform.iOS);
      expect(calls, isEmpty);

      await configureSystemUi(platform: TargetPlatform.android);
      expect(calls, hasLength(1));
      expect(calls.single.method, 'SystemChrome.setEnabledSystemUIMode');
      expect(calls.single.arguments, 'SystemUiMode.edgeToEdge');
    });
  });

  group('Android 提示文案與安全儲存設定', () {
    test('匯出圖片複製提示：Android 呼叫系統分享時顯示「已打开系统分享」，其餘平台維持原樣', () {
      expect(exportCopyPngMessage(result: ImageCopy.copied, web: false, platform: TargetPlatform.iOS), '已复制');
      expect(exportCopyPngMessage(result: ImageCopy.saved, web: false, platform: TargetPlatform.android), '已打开系统分享');
      expect(exportCopyPngMessage(result: null, web: false, platform: TargetPlatform.android), '无法分享图片，请改用下载');
      expect(
        exportCopyPngMessage(result: ImageCopy.saved, web: false, platform: TargetPlatform.windows),
        '本机不能复制图片，请改用下载',
      );
      expect(
        exportCopyPngMessage(result: ImageCopy.saved, web: true, platform: TargetPlatform.android),
        '此浏览器不能复制图片，请改用下载',
      );
    });

    testWidgets('系統通知頁：Android 提示可使用 Chrome 網頁版或 Webhook，iOS 維持 Bark 或 Webhook', (tester) async {
      final prev = debugDefaultTargetPlatformOverride;
      addTearDown(() => debugDefaultTargetPlatformOverride = prev);

      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await open(tester);
      await tapText(tester, '系统通知');
      expect(find.textContaining('Chrome'), findsOneWidget);
      expect(find.textContaining('Webhook'), findsOneWidget);
      expect(find.textContaining('Bark'), findsNothing);

      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await open(tester);
      await tapText(tester, '系统通知');
      expect(find.textContaining('Bark 或 Webhook'), findsOneWidget);
    });

    test('KeychainStore 預設設定 AndroidOptions(resetOnError: false)', () {
      final store = KeychainStore();
      expect(store.storage.aOptions.toMap()['resetOnError'], 'false');
    });
  });
}
