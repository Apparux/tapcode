// 輸入卡的插件槽與繁體轉換（lib/plugins/composer_addons.dart、lib/plugins/lang_convert/composer_addon.dart）：照網頁端量的
// 數字比（app/tool/spec/measure.mjs 的 zhtw 情境，手機 402×874：預覽框在輸入框下方 2、左右離框 10，368 寬；「转为繁体」與
// 箭頭 31.6＋24，跟送出鍵隔 6＋2），點「转为繁体」與「撤销」、沒有要轉的、發送前自動轉換、設定關了預覽，箭頭打開的選項
// （`MENU=1`：發送前自動轉換只影響這個會話、同步預覽、寫法存上伺服器）、預覽裡點詞換寫法（`CHOOSE=1`：只套用在這則草稿、
// 第二次選同一種時提議記住、以后都这样转），與淺色、深色的截圖（goldens/zhtw_*：空著的提示、打了簡體的預覽、選項、寫法
// 清單，跟 zhtw-*-phone-*.png 比）。引擎在測試開始前建好（真的字典）。
import 'dart:async' show Completer;
import 'dart:io';
import 'dart:ui' show BoxHeightStyle;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/pages/session/composer.dart';
import 'package:tap_code/plugins/composer_addons.dart';
import 'package:tap_code/plugins/lang_convert/composer_addon.dart';
import 'package:tap_code/plugins/lang_convert/engine.dart' show ZhTwStyle;
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/plugins/lang_convert/sync.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/option_menu.dart' show ChipLook, OptionChip;

import 'golden_tones.dart';
import 'login_test.dart' show enabled, phone, wrap;

const shot = ValueKey('zhtw-shot');

late ZhTwLoader loader;

/// 假的後端：語言轉換存在伺服器上的設定（讀、整份換掉），記下每次存的那一份。
class _SettingsApi extends Api {
  _SettingsApi([this.stored]) : super('http://fake', 't');

  Map<String, dynamic>? stored;
  final saved = <Map<String, dynamic>>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async => switch (path) {
    '/plugins' => {'plugins': <Object>[]} as T,
    '/plugins/lang-convert/settings' => {'settings': stored} as T,
    _ => throw ApiError('没有这个接口：$path', 404),
  };

  @override
  Future<T> put<T>(String path, [Object? body]) async {
    stored = ((body! as Map)['settings'] as Map).cast<String, dynamic>();
    saved.add(stored!);
    return {'ok': true} as T;
  }
}

class _FlakyPluginsApi extends Api {
  _FlakyPluginsApi({required this.failPlugins, Map<String, dynamic>? settings})
    : storedSettings = settings ?? <String, dynamic>{'preview': '0'},
      super('http://fake', 't');

  bool failPlugins;
  Map<String, dynamic>? storedSettings;
  var pluginsRequests = 0;

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path == '/plugins') {
      pluginsRequests++;
      if (failPlugins) throw const ApiError('服务暂时不可用', 503);
    }
    return switch (path) {
      '/plugins' => {'plugins': <Object>[]} as T,
      '/plugins/lang-convert/settings' => {'settings': storedSettings} as T,
      _ => throw ApiError('没有这个接口：$path', 404),
    };
  }
}

class _SlowSettingsApi extends Api {
  _SlowSettingsApi(this._firstRead, {required this.currentOnServer}) : super('http://fake', 't');

  final Future<Map<String, dynamic>?> _firstRead;
  Map<String, dynamic>? currentOnServer;
  var _reads = 0;
  final saved = <Map<String, dynamic>>[];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path == '/plugins') return {'plugins': <Object>[]} as T;
    if (path == '/plugins/lang-convert/settings') {
      _reads++;
      if (_reads == 1) return {'settings': await _firstRead} as T;
      return {'settings': currentOnServer} as T;
    }
    throw ApiError('没有这个接口：$path', 404);
  }

  @override
  Future<T> put<T>(String path, [Object? body]) async {
    currentOnServer = ((body! as Map)['settings'] as Map).cast<String, dynamic>();
    saved.add(currentOnServer!);
    return {'ok': true} as T;
  }
}

class _Bench {
  _Bench({String agent = 'claude', ZhTwSettings? settings, String? sessionId, Api? api}) {
    addon = LangConvertAddon(
      ComposerContext(
        agent: agent,
        controller: controller,
        focusNode: focus,
        onMissing: missing.add,
        sessionId: sessionId,
        api: api,
      ),
      loader: loader,
    );
    if (settings != null) {
      addon.settings = settings;
    } else if (api == null) {
      addon.settings = const ZhTwSettings(preview: true);
    }
  }

  final controller = TextEditingController();
  final focus = FocusNode();
  final sent = <String>[];
  final missing = <String>[];
  late final LangConvertAddon addon;

  Widget build() => RepaintBoundary(
    key: shot,
    child: Overlay(
      initialEntries: [
        OverlayEntry(
          builder: (context) => ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Composer(
                  agent: 'claude',
                  controller: controller,
                  focusNode: focus,
                  canInput: true,
                  blocked: '',
                  busy: false,
                  working: false,
                  pending: false,
                  onSend: (text, enter) async {
                    sent.add(text);
                    return true;
                  },
                  onInterrupt: () {},
                  lead: const OptionChip(text: 'Manual', label: '审批模式：Manual', look: ChipLook.mode, onTap: _noop),
                  trail: const OptionChip(text: 'Opus 5.5', label: '模型：Opus 5.5', look: ChipLook.model, onTap: _noop),
                  addons: [addon],
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

void _noop() {}

Future<_Bench> _show(
  WidgetTester tester, {
  String draft = '',
  Brightness brightness = Brightness.light,
  ZhTwSettings? settings,
  String? sessionId,
  Api? api,
}) async {
  await phone(tester);
  final bench = _Bench(settings: settings, sessionId: sessionId, api: api);
  bench.controller.text = draft;
  await tester.pumpWidget(wrap(bench.build(), brightness));
  await tester.pump();
  return bench;
}

/// 預覽裡可以換寫法的那個詞在畫面上的範圍（詞是預覽那一段字裡的一段，不是自己的元件）。[line]：整個行框高（網頁端的詞
/// 是 inline-block，淡底與寫法清單的位置照它）；不然是字的框。
Rect _word(WidgetTester tester, String word, {bool line = false}) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.byWidgetPredicate((widget) {
      if (widget is! RichText) return false;
      var choice = false;
      widget.text.visitChildren((span) {
        if (span is TextSpan && span.recognizer != null) choice = true;
        return !choice;
      });
      return choice;
    }),
  );
  final text = paragraph.text.toPlainText(includeSemanticsLabels: false);
  final at = text.indexOf(word);
  final box = paragraph
      .getBoxesForSelection(
        TextSelection(baseOffset: at, extentOffset: at + word.length),
        boxHeightStyle: line ? BoxHeightStyle.max : BoxHeightStyle.tight,
      )
      .first;
  return MatrixUtils.transformRect(paragraph.getTransformTo(null), box.toRect());
}

/// 截圖那一塊在 [at]（畫面上的位置）那一點的顏色（1 倍）。
Future<Color> _pixel(WidgetTester tester, Offset at) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(shot));
  final origin = boundary.localToGlobal(Offset.zero);
  final rgba = await tester.runAsync(() async {
    final image = await boundary.toImage();
    final data = await image.toByteData();
    final index = ((at.dy - origin.dy).floor() * image.width + (at.dx - origin.dx).floor()) * 4;
    image.dispose();
    return data!.buffer.asUint8List(index, 4).toList();
  });
  return Color.fromARGB(rgba![3], rgba[0], rgba[1], rgba[2]);
}

/// 兩個顏色每個色版差不到 [limit]。
Matcher _near(Color expected, [int limit = 2]) => predicate<Color>((actual) {
  int part(Color c, double Function(Color) of) => (of(c) * 255).round();
  return [
    (Color c) => c.r,
    (Color c) => c.g,
    (Color c) => c.b,
  ].every((of) => (part(actual, of) - part(expected, of)).abs() <= limit);
}, '接近 $expected');

/// 等浮出的小框長出來（淡入中的透明度還是 0 時底下沒有無障礙節點）。
Future<void> _grow(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

/// 收起畫面、收掉插件（提示的計時器跟著取消）。
Future<void> _close(WidgetTester tester, _Bench bench) async {
  await tester.pumpWidget(const SizedBox());
  bench.addon.dispose();
}

void main() {
  setUpAll(() async {
    loader = ZhTwLoader(read: () => File('assets/zhtw/zhtw.json').readAsString());
    await loader.load();
  });
  setUp(zhSessionOverrides.clear);

  for (final brightness in lightOnly) {
    testWidgets('空著：預覽框說會顯示什麼，「转为繁体」按不下（${brightness.name}）', (tester) async {
      final bench = await _show(tester, brightness: brightness);
      expect(find.text('输入的文字会在这里显示成繁体'), findsOneWidget);
      expect(enabled(tester, '转为繁体'), isFalse);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/zhtw_empty_${brightness.name}.png'));
      await _close(tester, bench);
    });

    testWidgets('打了簡體：預覽是轉成繁體的樣子，可以換寫法的詞畫底線（${brightness.name}）', (tester) async {
      final bench = await _show(tester, draft: '这个项目的代码有问题,帮我看看', brightness: brightness);
      // 可以換寫法的詞帶著無障礙名稱：比的是畫出來的字。
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is RichText && widget.text.toPlainText(includeSemanticsLabels: false) == '這個專案的程式碼有問題，幫我看看',
        ),
        findsOneWidget,
      );
      expect(enabled(tester, '转为繁体'), isTrue);
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/zhtw_draft_${brightness.name}.png'));
      await _close(tester, bench);
    });
  }

  testWidgets('位置照網頁端：預覽框在輸入框下方 2、左右離框 10；「转为繁体」與箭頭跟送出鍵隔 8', (tester) async {
    final bench = await _show(tester);
    // zhtw-draft-phone-light.txt：輸入卡 [6,733.6 390×…]，預覽 [17,770 368×29.3]；轉換鍵 [293.9,803.3 55.6×31.6]，送出鍵
    // [357.4,803.3 31.6×31.6]。
    final card = tester.getRect(find.byType(Composer));
    final preview = tester.getRect(
      find.ancestor(of: find.bySemanticsLabel(RegExp('^转成繁体后的样子')), matching: find.byType(SingleChildScrollView)),
    );
    expect(preview.left - card.left, moreOrLessEquals(17 - 6, epsilon: 0.1));
    expect(preview.width, moreOrLessEquals(368, epsilon: 0.1));
    expect(preview.height, moreOrLessEquals(29.3, epsilon: 0.6));
    final convert = tester.getRect(find.bySemanticsLabel('转为繁体'));
    final more = tester.getRect(find.bySemanticsLabel('语言转换选项'));
    final send = tester.getRect(find.bySemanticsLabel('发送'));
    expect(convert.width, moreOrLessEquals(31.6, epsilon: 0.1));
    expect(more.width, moreOrLessEquals(24, epsilon: 0.1));
    expect(more.left, moreOrLessEquals(convert.right, epsilon: 0.1));
    expect(send.left - more.right, moreOrLessEquals(357.4 - 349.5, epsilon: 0.2));
    expect(send.top - preview.bottom, moreOrLessEquals(803.3 - 799.3, epsilon: 0.6));
    await _close(tester, bench);
  });

  testWidgets('點「转为繁体」：整則轉成繁體，上方浮出「已转为繁体」與「撤销」；撤销還原', (tester) async {
    final bench = await _show(tester, draft: '这个项目的代码有问题,帮我看看');
    await tester.tap(find.bySemanticsLabel('转为繁体'));
    await tester.pump();
    await tester.pump();
    expect(bench.controller.text, '這個專案的程式碼有問題，幫我看看');
    expect(find.text('已转为繁体'), findsOneWidget);
    // zhtw-convert-phone-light.txt：提示 [236,692.6 151×34]，右緣離輸入卡右緣 9、底邊在輸入卡上緣往上 7。
    final card = tester.getRect(find.byType(Composer));
    final close = tester.getRect(find.bySemanticsLabel('关闭提示'));
    expect(card.right - close.right, moreOrLessEquals(396 - 383, epsilon: 0.6));
    expect(card.top - close.bottom, moreOrLessEquals(733.6 - 722.6, epsilon: 0.6));
    await tester.tap(find.bySemanticsLabel('撤销'));
    await tester.pump();
    await tester.pump();
    expect(bench.controller.text, '这个项目的代码有问题,帮我看看');
    expect(find.text('已转为繁体'), findsNothing);
    await _close(tester, bench);
  });

  testWidgets('已經是繁體：預覽註明「无需转换」，點了說沒有要轉的；三秒後提示自己收起', (tester) async {
    final bench = await _show(tester, draft: '這個已經是繁體');
    expect(find.text('无需转换'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('转为繁体'));
    await tester.pump();
    await tester.pump();
    expect(find.text('没有需要转换的简体字或标点'), findsOneWidget);
    expect(bench.controller.text, '這個已經是繁體');
    await tester.pump(const Duration(seconds: 3));
    await tester.pump();
    expect(find.text('没有需要转换的简体字或标点'), findsNothing);
    await _close(tester, bench);
  });

  testWidgets('設定開著「发送前自动转为繁体」：送出前整則轉好，送出的是繁體；斜杠命令照原樣', (tester) async {
    final bench = await _show(
      tester,
      draft: '这个项目的代码有问题',
      settings: const ZhTwSettings(convertOnSend: {'claude': true}),
    );
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    await tester.pump();
    expect(bench.sent, ['這個專案的程式碼有問題']);
    expect(bench.controller.text, isEmpty);
    bench.controller.text = '/compact 保留重点';
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pump();
    await tester.pump();
    expect(bench.sent.last, '/compact 保留重点');
    await _close(tester, bench);
  });

  testWidgets('設定關了同步預覽：沒有預覽框，「转为繁体」照樣在；插件停用了都不出現', (tester) async {
    var bench = await _show(tester, draft: '这个项目', settings: const ZhTwSettings(preview: false));
    expect(find.bySemanticsLabel(RegExp('^转成繁体后的样子')), findsNothing);
    expect(find.bySemanticsLabel('转为繁体'), findsOneWidget);
    await _close(tester, bench);
    bench = await _show(tester, draft: '这个项目', settings: const ZhTwSettings(enabled: false));
    expect(find.bySemanticsLabel(RegExp('^转成繁体后的样子')), findsNothing);
    expect(find.bySemanticsLabel('转为繁体'), findsNothing);
    await _close(tester, bench);
  });

  testWidgets('箭頭打開選項：從箭頭上方 10 升起、右邊對齊；點外面、Esc 收起', (tester) async {
    final bench = await _show(tester, draft: '这个项目');
    await tester.tap(find.bySemanticsLabel('语言转换选项'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    // zhtw-MENU-phone-light.txt：選項 [35,579.9 274.8×213.4]，轉換鍵那一組 [254.3,803.3 55.6×31.6]。
    final menu = tester.getRect(find.bySemanticsLabel('发送前自动转为繁体')).inflate(0);
    final more = tester.getRect(find.bySemanticsLabel('语言转换选项'));
    final panel = tester.getRect(
      find.ancestor(of: find.bySemanticsLabel('发送前自动转为繁体'), matching: find.byType(SingleChildScrollView)),
    );
    expect(panel.right + 5, moreOrLessEquals(more.right, epsilon: 0.2));
    expect(more.top - (panel.bottom + 5), moreOrLessEquals(10, epsilon: 0.2));
    expect(panel.width + 10, moreOrLessEquals(274.86, epsilon: 0.2));
    // 說明含「与文件引用」折成三行：網頁端的小字 12、行高 1.5，多一行是 18（兩行時為 70.2）。
    expect(menu.height, moreOrLessEquals(88.2, epsilon: 1.5));
    expect(find.text('只影响这个会话；默认值在设置里改。斜杠命令、反引号里的代码与文件引用不转'), findsOneWidget);
    expect(find.bySemanticsLabel('日常'), findsOneWidget);
    // 點外面收起。
    await tester.tapAt(const Offset(200, 100));
    await tester.pump();
    expect(find.bySemanticsLabel('发送前自动转为繁体'), findsNothing);
    // Esc 收起（淡入中的透明度還是 0 時底下沒有無障礙節點：先等它長出來）。
    await tester.tap(find.bySemanticsLabel('语言转换选项'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.bySemanticsLabel('发送前自动转为繁体'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.bySemanticsLabel('发送前自动转为繁体'), findsNothing);
    await _close(tester, bench);
  });

  testWidgets('全新安裝啟用後同步預覽預設關閉，手動打開存 preview: 1；舊版留下的空物件或未存過 preview 一律關閉', (tester) async {
    // 全新安裝（後端寫入 {'preview': '0'} 或 settings 為 null）：同步預覽關閉，「转为繁体」按鈕可用，手動開啟後存 '1'。
    final freshApi = _SettingsApi({'preview': '0'});
    var bench = await _show(tester, draft: '这个项目', api: freshApi);
    await tester.pump();
    expect(bench.addon.settings.preview, isFalse);
    expect(find.bySemanticsLabel(RegExp('^转成繁体后的样子')), findsNothing);
    expect(find.bySemanticsLabel('转为繁体'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('语言转换选项'));
    await _grow(tester);
    await tester.tap(find.bySemanticsLabel('同步预览'));
    await tester.pump();
    await tester.pump();
    expect(bench.addon.settings.preview, isTrue);
    expect(find.bySemanticsLabel(RegExp('^转成繁体后的样子')), findsOneWidget);
    expect(freshApi.saved.last, {'preview': '1'});
    await _close(tester, bench);

    // 舊版原生 App 將同步預覽切回開啟時會刪除 preview 鍵留下 `{}`：與從未存過分不出來，一律關閉。
    final legacyEmptyApi = _SettingsApi(<String, dynamic>{});
    bench = await _show(tester, draft: '这个项目', api: legacyEmptyApi);
    await tester.pump();
    expect(bench.addon.settings.preview, isFalse);
    expect(find.bySemanticsLabel(RegExp('^转成繁体后的样子')), findsNothing);
    await _close(tester, bench);

    // 既有部署（伺服器已有其他舊設定但未存 preview 鍵）：從未明確存過，關閉；其他設定照舊。
    final existingApi = _SettingsApi({'style': 'formal'});
    bench = await _show(tester, draft: '这个项目', api: existingApi);
    await tester.pump();
    expect(bench.addon.settings.preview, isFalse);
    expect(bench.addon.settings.style, ZhTwStyle.formal);
    expect(find.bySemanticsLabel(RegExp('^转成繁体后的样子')), findsNothing);
    await _close(tester, bench);
  });

  testWidgets('/plugins 暫時性讀取失敗時保守不閃出新裝停用插件、既有自動轉換照常套用且稍後自動重試；未讀完改寫法等讀完補寫', (tester) async {
    // 1. 全新安裝（settings 為 preview: '0'）遇到 /plugins 503：保守不啟用；2 秒後網路恢復自動重試載入，不必等修訂號改變。
    final flakyFresh = _FlakyPluginsApi(failPlugins: true);
    var bench = await _show(tester, draft: '这个项目', api: flakyFresh);
    await tester.pump();
    expect(bench.addon.settings.enabled, isFalse);
    expect(find.bySemanticsLabel('转为繁体'), findsNothing);
    flakyFresh.failPlugins = false;
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(bench.addon.settings.enabled, isTrue);
    expect(find.bySemanticsLabel('转为繁体'), findsOneWidget);
    await _close(tester, bench);

    // 2. 既有使用者已開啟发送前自动转换（convertOnSend: claude）遇到 /plugins 503：照舊讀取設定，當下送出仍套用繁體轉換。
    final flakyExisting = _FlakyPluginsApi(
      failPlugins: true,
      settings: {'preview': '1', 'convertOnSend': '{"claude":true}'},
    );
    bench = await _show(tester, draft: '这个项目的代码', api: flakyExisting);
    await tester.pump();
    expect(await bench.addon.prepareSend('这个项目的代码'), '這個專案的程式碼');
    await _close(tester, bench);

    // 3. 初始設定尚在網路讀取中就呼叫 setStyle：等讀取完成（伺服器預覽為開啟）後才寫回，不誤寫 preview: '0'。
    final slowGate = Completer<Map<String, dynamic>?>();
    final slowApi = _SlowSettingsApi(slowGate.future, currentOnServer: {'preview': '1'});
    bench = await _show(tester, draft: '这个项目', api: slowApi);
    bench.addon.setStyle(ZhTwStyle.formal);
    expect(slowApi.saved, isEmpty);
    slowGate.complete({'preview': '1'});
    await tester.pump();
    await tester.pump();
    expect(bench.addon.settings.preview, isTrue);
    expect(bench.addon.settings.style, ZhTwStyle.formal);
    expect(slowApi.saved.single, {'preview': '1', 'style': 'formal'});
    await _close(tester, bench);
  });

  testWidgets('清單持續讀不到時共用計時器依 2、4、8、16、32、60 秒退避重試，讀到後停止，釋放時取消無殘留', (tester) async {
    final backoffApi = _FlakyPluginsApi(failPlugins: true);
    final bench = await _show(tester, draft: '这个项目', sessionId: 's1', api: backoffApi);
    final fieldController = TextEditingController();
    final fieldFocus = FocusNode();
    // 同一台伺服器同時打開小輸入框：與輸入卡共用同一個退避計時器，每次重試只送出一次 /plugins 請求。
    final fieldAddon = LangConvertAddon(
      ComposerContext(
        agent: 'claude',
        controller: fieldController,
        focusNode: fieldFocus,
        sessionId: 's1',
        field: true,
        api: backoffApi,
      ),
      loader: loader,
    );
    await tester.pump();
    expect(backoffApi.pluginsRequests, 1);

    var expectedRequests = 1;
    for (final seconds in [2, 4, 8, 16, 32, 60, 60]) {
      await tester.pump(Duration(seconds: seconds - 1));
      expect(backoffApi.pluginsRequests, expectedRequests, reason: '間隔 ${seconds}s 到期前不應提前發送請求');
      await tester.pump(const Duration(seconds: 1));
      expectedRequests++;
      expect(backoffApi.pluginsRequests, expectedRequests, reason: '間隔 ${seconds}s 到期時只送出 1 次共用重試請求');
    }

    // 連線恢復、下一次退避（60s）讀到清單後：兩個欄位皆更新為啟用，且計時器完全停止。
    backoffApi.failPlugins = false;
    await tester.pump(const Duration(seconds: 60));
    await tester.pump();
    expectedRequests++;
    expect(backoffApi.pluginsRequests, expectedRequests);
    expect(bench.addon.settings.enabled, isTrue);
    expect(fieldAddon.settings.enabled, isTrue);

    await tester.pump(const Duration(seconds: 180));
    expect(backoffApi.pluginsRequests, expectedRequests, reason: '成功讀到清單後不再發送重試請求');

    fieldAddon.dispose();
    fieldController.dispose();
    fieldFocus.dispose();
    await _close(tester, bench);

    // 伺服器仍讀不到清單期間釋放所有輸入卡：計時器一併取消，後續不再發送任何請求亦無殘留 Timer。
    final disposeApi = _FlakyPluginsApi(failPlugins: true);
    final shortLived = await _show(tester, draft: '这个项目', api: disposeApi);
    await tester.pump();
    expect(disposeApi.pluginsRequests, 1);
    await _close(tester, shortLived);
    await tester.pump(const Duration(seconds: 120));
    expect(disposeApi.pluginsRequests, 1, reason: '輸入卡釋放後退避計時器已取消');
  });

  testWidgets('「发送前自动转为繁体」只影響這個會話（同一個會話的輸入卡與小欄位一起變）；預覽、寫法存上伺服器', (tester) async {
    final api = _SettingsApi({'preview': '1'});
    final bench = await _show(tester, draft: '这个项目', sessionId: 's1', api: api);
    await tester.pump();
    // 同一個會話的小欄位（拒绝并说明）也有一份。
    final other = LangConvertAddon(
      ComposerContext(
        agent: 'claude',
        controller: TextEditingController(),
        focusNode: FocusNode(),
        sessionId: 's1',
        field: true,
      ),
      loader: loader,
    );
    final elsewhere = LangConvertAddon(
      ComposerContext(agent: 'claude', controller: TextEditingController(), focusNode: FocusNode(), sessionId: 's2'),
      loader: loader,
    );
    await tester.tap(find.bySemanticsLabel('语言转换选项'));
    await _grow(tester);
    await tester.tap(find.bySemanticsLabel('发送前自动转为繁体'));
    await tester.pump();
    expect(bench.addon.autoConvert, isTrue);
    expect(other.autoConvert, isTrue);
    expect(elsewhere.autoConvert, isFalse);
    expect(api.saved, isEmpty);
    // 同步預覽：關了預覽框就不在，存上伺服器（`preview: '0'`）。
    await tester.tap(find.bySemanticsLabel('同步预览'));
    await tester.pump();
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp('^转成繁体后的样子')), findsNothing);
    expect(api.saved.last, {'preview': '0'});
    // 寫法：正式。
    await tester.tap(find.bySemanticsLabel('正式'));
    await tester.pump();
    await tester.pump();
    expect(bench.addon.settings.style, ZhTwStyle.formal);
    expect(api.saved.last, {'preview': '0', 'style': 'formal'});
    other.dispose();
    elsewhere.dispose();
    await _close(tester, bench);
  });

  testWidgets('預覽裡點詞：上方列出寫法，選了只套用在這則草稿；第二次選同一種提議記住；以后都这样转', (tester) async {
    final api = _SettingsApi({'preview': '1'});
    final bench = await _show(tester, draft: '别删依赖', api: api);
    await tester.pump();
    expect(find.semantics.byLabel('別，原文“别”，点选可换写法'), findsOne);
    await tester.tapAt(_word(tester, '別').center);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    // zhtw-CHOOSE-phone-light.txt：寫法清單 [47,634.3 163.4×134.7]，左邊對著那個詞，底邊在詞的上方 6（詞是 inline-block，
    // zhtw-choice.mjs 量的 [47,774.98 12×19.31]：整個行框高）。
    expect(find.text('原文'), findsOneWidget);
    expect(find.text('默认'), findsOneWidget);
    final panel = tester.getRect(find.ancestor(of: find.text('原文'), matching: find.byType(IntrinsicWidth)));
    final at = _word(tester, '別', line: true);
    expect(panel.left - 5, moreOrLessEquals(at.left, epsilon: 0.6));
    expect(at.top - (panel.bottom + 5), moreOrLessEquals(6, epsilon: 0.6));
    expect(panel.width + 10, moreOrLessEquals(163.4, epsilon: 0.6));
    // 選「彆」：只套用在這則草稿（預覽換了，草稿沒動），記一次點選。
    await tester.tap(find.bySemanticsLabel('彆'));
    await tester.pump();
    await tester.pump();
    expect(find.text('原文'), findsNothing);
    expect(bench.controller.text, '别删依赖');
    expect(find.semantics.byLabel('彆，原文“别”，点选可换写法'), findsOne);
    expect(api.saved.single, {'preview': '1', 'picks': '{"别":{"彆":1}}'});
    expect(await bench.addon.prepareSend('别删依赖'), '别删依赖');
    // 第二次選同一種：提議以後都這樣轉，「好」加進個人詞庫。
    await tester.tapAt(_word(tester, '彆').center);
    await _grow(tester);
    await tester.tap(find.bySemanticsLabel('別'));
    await tester.pump();
    await tester.tapAt(_word(tester, '別').center);
    await _grow(tester);
    await tester.tap(find.bySemanticsLabel('彆'));
    await tester.pump();
    await tester.pump();
    expect(find.text('以后“别”都转成“彆”吗？'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('好'));
    await tester.pump();
    await tester.pump();
    expect(bench.addon.settings.personal, {'别': '彆'});
    expect(api.stored!['personal'], '[["别","彆"]]');
    // 來自個人詞庫的詞：最下面那一顆是「从个人词库移除」。
    await tester.tapAt(_word(tester, '彆').center);
    await _grow(tester);
    expect(find.bySemanticsLabel('从个人词库移除'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('从个人词库移除'));
    await tester.pump();
    await tester.pump();
    expect(bench.addon.settings.personal, isEmpty);
    expect(api.stored!.containsKey('personal'), isFalse);
    // 「以后都这样转」：照現在的寫法（這則草稿選過的「彆」）加進個人詞庫（網頁端移出詞庫時不動這則草稿的選擇）。
    await tester.tapAt(_word(tester, '彆').center);
    await _grow(tester);
    await tester.tap(find.bySemanticsLabel('以后都这样转'));
    await tester.pump();
    await tester.pump();
    expect(find.text('已加入个人词库：别 → 彆'), findsOneWidget);
    expect(bench.addon.settings.personal, {'别': '彆'});
    await _close(tester, bench);
  });

  // zhtw-choice.mjs（網頁端，手機）：詞是 inline-block 的按鈕 [47,774.98 12×19.31]（字的框 17 高），`::after` 往外上下 6、
  // 左右 2；點在左邊 2.5 以內、上面 5.5 以內（預覽框的留白）都還是這個詞，再外面是預覽框。
  testWidgets('可以換寫法的詞：點在字外面留的一圈（左右 2、上下 6，被預覽框裁掉）也打開寫法清單，再外面不算', (tester) async {
    final bench = await _show(tester, draft: '别删依赖');
    await tester.pump();
    final word = _word(tester, '別', line: true);
    Future<void> tapAt(Offset at) async {
      await tester.tapAt(at);
      await _grow(tester);
    }

    // 左邊 1.5：字外面，還在那一圈裡；再點一次收起。
    await tapAt(Offset(word.left - 1.5, word.center.dy));
    expect(find.text('原文'), findsOneWidget);
    await tapAt(Offset(word.left - 1.5, word.center.dy));
    expect(find.text('原文'), findsNothing);
    // 上面 4.5：預覽框上面的留白（5）裡，也算。
    await tapAt(Offset(word.center.dx, word.top - 4.5));
    expect(find.text('原文'), findsOneWidget);
    await tapAt(Offset(word.center.dx, word.top - 4.5));
    expect(find.text('原文'), findsNothing);
    // 左邊 3：那一圈外面，不算。
    await tapAt(Offset(word.left - 3, word.center.dy));
    expect(find.text('原文'), findsNothing);
    await _close(tester, bench);
  });

  testWidgets('滑鼠滑過詞或它外面的一圈：整個行框高、圓角 3 的淡底（--fg 7%）淡入，移開淡出；點線離基線 4、一點 2 隔 2', (tester) async {
    final bench = await _show(tester, draft: '别删依赖');
    await tester.pump();
    final c = TapTheme.colorsOf(tester.element(find.byType(Composer)));
    final word = _word(tester, '別', line: true);
    final glyph = _word(tester, '別');
    // 字的上面、行框裡（淡底的範圍；網頁端 4 倍截圖量的：淡底從行框頂到底，字色的點線疊在最下面）。
    final probe = Offset(word.center.dx, word.top + 0.5);
    expect(await _pixel(tester, probe), _near(c.muted));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset(word.left - 20, word.center.dy));
    addTearDown(mouse.removePointer);
    await mouse.moveTo(Offset(word.left - 1.5, word.center.dy));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    // 網頁端的淡底量到 (226,226,228)：--muted 上疊 --fg 的 7%。
    final lit = Color.lerp(c.muted, c.fg.withValues(alpha: 1), 0.07)!;
    expect(await _pixel(tester, probe), _near(lit));
    // 點線（滑過時是字色）：上緣在基線下 4，網頁端剛好在字的框底下（4 倍截圖：字的框底 768.2、點線 768–770）；一點 2、
    // 隔 2，從字的左緣往左 1 起。
    bool fg(Color color) => _near(c.fg, 30).matches(color, {});
    double? dotRow;
    for (var y = glyph.bottom.floorToDouble() - 2; y < glyph.bottom + 4; y += 1) {
      if (fg(await _pixel(tester, Offset(glyph.left + 0.5, y))) &&
          !fg(await _pixel(tester, Offset(glyph.left + 2.5, y)))) {
        dotRow = y;
        break;
      }
    }
    expect(dotRow, isNotNull);
    expect(dotRow! - glyph.bottom, inInclusiveRange(-1, 1));
    expect(fg(await _pixel(tester, Offset(glyph.left - 0.5, dotRow + 1))), isTrue, reason: '從字的左緣往左 1 起');
    expect(fg(await _pixel(tester, Offset(glyph.left + 3.5, dotRow + 1))), isTrue, reason: '第二點在左緣往右 3 起');
    expect(fg(await _pixel(tester, Offset(glyph.left + 0.5, dotRow + 2))), isFalse, reason: '粗 2');
    // 移開（那一圈外面）：淡出。
    await mouse.moveTo(Offset(word.left - 3, word.center.dy));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(await _pixel(tester, probe), _near(c.muted));
    await _close(tester, bench);
  });

  testWidgets('手指點開寫法清單、再點一次收起：打開時有淡底，收起之後不留（滑過的淡底只給滑鼠）', (tester) async {
    // 網頁端使用 @media (hover: hover) 避免觸控裝置上點擊後 :hover 黏著；App 的淡底照 MouseRegion 的滑過，
    // 手指不會觸發。
    final bench = await _show(tester, draft: '别删依赖');
    await tester.pump();
    final c = TapTheme.colorsOf(tester.element(find.byType(Composer)));
    final word = _word(tester, '別', line: true);
    final probe = Offset(word.center.dx, word.top + 0.5);
    await tester.tapAt(word.center);
    await _grow(tester);
    expect(find.text('原文'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 200));
    expect(await _pixel(tester, probe), isNot(_near(c.muted)), reason: '打開時的淡底（網頁端的 aria-expanded）');
    await tester.tapAt(word.center);
    await _grow(tester);
    expect(find.text('原文'), findsNothing);
    await tester.pump(const Duration(milliseconds: 200));
    expect(await _pixel(tester, probe), _near(c.muted));
    await _close(tester, bench);
  });

  for (final brightness in Brightness.values) {
    testWidgets('選項與寫法清單（${brightness.name}）', (tester) async {
      final bench = await _show(tester, draft: '别删依赖，改用简体写的命令，优化一下打开的速度', brightness: brightness);
      await tester.tap(find.bySemanticsLabel('语言转换选项'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/zhtw_menu_${brightness.name}.png'));
      await tester.tapAt(const Offset(200, 100));
      await tester.pump();
      await tester.tapAt(_word(tester, '別').center);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      if (brightness == Brightness.light) {
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/zhtw_chooser_${brightness.name}.png'));
      }
      await _close(tester, bench);
    });
  }
}
