// 在輸入卡貼上截圖或檔案（對應網頁端 Composer.tsx 的 onPaste、composer.ts 的 pastedFiles）：⌘V 時問原生那邊剪貼簿
// 裡的檔案（平台通道 `tap-code/paste` 的 read），要上傳的交給會話畫面，沒有就照常貼文字；系統的「粘贴」（iPhone 長按的選單、
// Mac 選單列）由原生那邊讀好經 `paste` 交過來，只交給有焦點、能輸入的輸入卡（拿到焦點時送 `accept`）；iPhone 的系統選單
// 在會話畫面收檔案時一律給「粘贴」（Flutter 原本只在剪貼簿有文字時給）。
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextField;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/platform/paste_files.dart';

import 'composer_test.dart' show Harness, phone;
import 'login_test.dart' show wrap;

const _channel = MethodChannel('tap-code/paste');

/// 一張假的截圖（內容不重要，上傳的是位元組）。
final _png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 1, 2, 3, 4]);

Map<String, Object?> _clip(
  String text,
  List<(String, String, Uint8List?)> files, {
  List<String>? types,
  Set<String> directories = const {},
}) => {
  'text': text,
  'types': ?types,
  'files': [
    for (final (name, type, data) in files)
      {'name': name, 'type': type, 'data': ?data, if (directories.contains(name)) 'directory': true},
  ],
};

void main() {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  Map<String, Object?>? clip;
  var clipboardText = '';

  setUp(() {
    PasteFiles.reset();
    calls = [];
    clip = null;
    clipboardText = '';
    messenger.setMockMethodCallHandler(_channel, (call) async {
      calls.add(call);
      return call.method == 'read' ? clip : null;
    });
    // Flutter 自己的貼上（照常貼文字時）讀這裡。
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      return switch (call.method) {
        'Clipboard.getData' => {'text': clipboardText},
        'Clipboard.hasStrings' => {'value': clipboardText.isNotEmpty},
        _ => null,
      };
    });
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(_channel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    PasteFiles.reset();
  });

  /// 打開輸入卡（Mac 的按鍵），打幾個字；傳回收到的檔案。
  Future<(Harness, List<List<PastedFile>>)> open(WidgetTester tester, {bool canInput = true}) async {
    await phone(tester);
    final h = Harness();
    final pasted = <List<PastedFile>>[];
    await tester.pumpWidget(wrap(h.build(canInput: canInput, onPasteFiles: pasted.add), Brightness.light));
    await tester.tap(find.byType(CupertinoTextField));
    await tester.enterText(find.byType(CupertinoTextField), '看看');
    await tester.pump();
    return (h, pasted);
  }

  Future<void> commandV(WidgetTester tester) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    await tester.pump();
  }

  testWidgets('⌘V：剪貼簿有截圖時交給會話畫面上傳，不貼文字', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      final (h, pasted) = await open(tester);
      clip = _clip('', [('image.png', 'image/png', _png)]);
      await commandV(tester);
      expect(calls.map((call) => call.method), contains('read'));
      expect(pasted, hasLength(1));
      expect(pasted.single.single.name, 'image.png');
      expect(pasted.single.single.type, 'image/png');
      expect(pasted.single.single.bytes, _png);
      expect(h.controller.text, '看看');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('⌘V：Word 富文字附圖貼文字；Finder 圖片檔、Safari 圖片與 Chrome 圖片皆上傳', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      final (h, pasted) = await open(tester);
      clipboardText = '表格里的文字';
      clip = _clip(
        clipboardText,
        [('image.png', 'image/png', _png)],
        types: const ['public.rtf', 'public.utf8-plain-text', 'public.tiff'],
      );
      await commandV(tester);
      expect(pasted, isEmpty);
      expect(h.controller.text, '看看表格里的文字');
      clipboardText = '再一段';
      clip = _clip(clipboardText, const [], types: const ['public.utf8-plain-text']);
      await commandV(tester);
      expect(pasted, isEmpty);
      expect(h.controller.text, '看看表格里的文字再一段');
      // Finder 拷貝的圖片檔（帶 public.file-url 與檔名純文字）：上傳圖片檔，不貼檔名。
      clipboardText = 'shot.png';
      clip = _clip(
        clipboardText,
        [('shot.png', 'image/png', _png)],
        types: const ['public.file-url', 'public.utf8-plain-text', 'public.tiff'],
      );
      await commandV(tester);
      expect(pasted, hasLength(1));
      expect(pasted.last.single.name, 'shot.png');
      expect(h.controller.text, '看看表格里的文字再一段');
      // Safari 拷貝圖像（帶圖片網址純文字）：上傳圖片，不貼網址。
      clipboardText = 'https://example.com/pic/cat.png';
      clip = _clip(
        clipboardText,
        [('image.png', 'image/png', _png)],
        types: const ['public.tiff', 'public.url', 'public.url-name', 'public.utf8-plain-text'],
      );
      await commandV(tester);
      expect(pasted, hasLength(2));
      expect(pasted.last.single.name, 'image.png');
      expect(h.controller.text, '看看表格里的文字再一段');
      // Chrome 拷貝圖片（PNG + HTML，無純文字）：上傳圖片。
      clipboardText = '';
      clip = _clip('', [('image.png', 'image/png', _png)], types: const ['public.png', 'public.html']);
      await commandV(tester);
      expect(pasted, hasLength(3));
      // Excel / Word 複製單一網址儲存格（RTF + HTML + 預覽圖 + 單一網址，無 public.url）：貼純文字，不上傳預覽圖。
      clipboardText = 'https://example.com/cell';
      clip = _clip(
        clipboardText,
        [('image.png', 'image/png', _png)],
        types: const ['public.rtf', 'public.html', 'public.utf8-plain-text', 'public.tiff'],
      );
      await commandV(tester);
      expect(pasted, hasLength(3));
      expect(h.controller.text, '看看表格里的文字再一段https://example.com/cell');
      // 不是圖片的檔案（Finder 拷貝的記錄檔，文字是檔名）：上傳。
      clip = _clip('a.log', [('a.log', 'text/plain', Uint8List.fromList('日志'.codeUnits))]);
      await commandV(tester);
      expect(pasted.last.single.name, 'a.log');
      expect(h.controller.text, '看看表格里的文字再一段https://example.com/cell');
      // 原生那邊沒有這個通道（舊的殼）：照常貼文字。
      messenger.setMockMethodCallHandler(_channel, (call) async => throw MissingPluginException());
      clipboardText = '！';
      await commandV(tester);
      expect(h.controller.text, '看看表格里的文字再一段https://example.com/cell！');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Mac 選單列「编辑 → 粘贴」（menuPaste）：走 Flutter PasteTextIntent，支援上傳、選取取代、組字與唯讀檢查', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      Future<void> triggerMenuPaste() async {
        await messenger.handlePlatformMessage(
          'tap-code/paste',
          const StandardMethodCodec().encodeMethodCall(const MethodCall('menuPaste')),
          (_) {},
        );
        await tester.pump();
        await tester.pump();
      }

      // 1. 會話輸入卡：選單「粘贴」於游標選取範圍貼上純文字。
      final (h, pasted) = await open(tester);
      h.controller.selection = const TextSelection(baseOffset: 1, extentOffset: 2);
      await tester.pump();
      clipboardText = '贴上的字';
      clip = _clip(clipboardText, const [], types: const ['public.utf8-plain-text']);
      await triggerMenuPaste();
      expect(pasted, isEmpty);
      expect(h.controller.text, '看贴上的字');
      expect(h.controller.selection, const TextSelection.collapsed(offset: 5));

      // 2. 會話輸入卡：剪貼簿有圖片時，選單「粘贴」同樣走 _PasteAction 交給會話畫面上傳。
      clipboardText = '';
      clip = _clip('', [('menu_shot.png', 'image/png', _png)], types: const ['public.png']);
      await triggerMenuPaste();
      expect(pasted, hasLength(1));
      expect(pasted.single.single.name, 'menu_shot.png');
      expect(h.controller.text, '看贴上的字');

      // 3. 會話輸入卡：Excel 單一網址富文字經選單「粘贴」時不當圖片上傳，照常貼網址純文字。
      clipboardText = 'https://example.com';
      clip = _clip(
        clipboardText,
        [('image.png', 'image/png', _png)],
        types: const ['public.rtf', 'public.html', 'public.utf8-plain-text', 'public.tiff'],
      );
      await triggerMenuPaste();
      expect(pasted, hasLength(1));
      expect(h.controller.text, '看贴上的字https://example.com');

      // 4. 組字中（拼音 composing 範圍有效）點選單「粘贴」與按 ⌘V 走同一條 Flutter 原生 PasteTextIntent，保留組字範圍且結果逐欄位一致。
      clipboardText = '贴入';
      clip = _clip(clipboardText, const [], types: const ['public.utf8-plain-text']);
      const composingSeed = TextEditingValue(
        text: '看ni',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 1, end: 3),
      );
      h.controller.value = composingSeed;
      await tester.pump();
      await commandV(tester);
      final cmdVResult = h.controller.value;
      expect(cmdVResult.text, '看ni贴入');
      expect(cmdVResult.composing, const TextRange(start: 1, end: 5));

      h.controller.value = composingSeed;
      await tester.pump();
      await triggerMenuPaste();
      expect(h.controller.value, cmdVResult);

      // 5. 一般輸入框（未包 Composer）：選單「粘贴」走 EditableText 原生 PasteTextIntent；唯讀欄位時不貼入。
      final plainController = TextEditingController(text: '头尾');
      final plainFocus = FocusNode();
      addTearDown(() {
        plainController.dispose();
        plainFocus.dispose();
      });
      await tester.pumpWidget(
        wrap(CupertinoTextField(controller: plainController, focusNode: plainFocus), Brightness.light),
      );
      await tester.tap(find.byType(CupertinoTextField));
      await tester.pump();
      PasteFiles.listen();
      plainController.selection = const TextSelection.collapsed(offset: 1);
      await tester.pump();
      clipboardText = '中间';
      await triggerMenuPaste();
      expect(plainController.text, '头中间尾');
      expect(plainController.selection, const TextSelection.collapsed(offset: 3));

      await tester.pumpWidget(
        wrap(CupertinoTextField(controller: plainController, focusNode: plainFocus, readOnly: true), Brightness.light),
      );
      plainFocus.requestFocus();
      await tester.pump();
      clipboardText = '唯读';
      await triggerMenuPaste();
      expect(plainController.text, '头中间尾');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('系統的「粘贴」交來的檔案只給有焦點、能輸入的輸入卡；拿到焦點時說要收，失去焦點時說不收', (tester) async {
    final (h, pasted) = await open(tester);
    expect(calls.where((call) => call.method == 'accept').map((call) => call.arguments), [true]);
    Future<void> nativePaste() async {
      await messenger.handlePlatformMessage(
        'tap-code/paste',
        const StandardMethodCodec().encodeMethodCall(MethodCall('paste', _clip('', [('照片.png', 'image/png', _png)]))),
        (_) {},
      );
      await tester.pump();
    }

    await nativePaste();
    expect(pasted.single.single.name, '照片.png');
    h.focus.unfocus();
    await tester.pump();
    expect(calls.where((call) => call.method == 'accept').map((call) => call.arguments), [true, false]);
    await nativePaste();
    expect(pasted, hasLength(1), reason: '沒有焦點時不收');
    // 不能輸入（輸入權在另一台）：拿到焦點也不收。
    await tester.pumpWidget(wrap(h.build(canInput: false, onPasteFiles: pasted.add), Brightness.light));
    h.focus.requestFocus();
    await tester.pump();
    await nativePaste();
    expect(pasted, hasLength(1));
    expect(calls.where((call) => call.method == 'accept').map((call) => call.arguments), [true, false]);
  });

  testWidgets('Windows 的 Ctrl+V：檔案總管拷貝的檔案、截圖與瀏覽器的圖片上傳；Excel、Word 附帶預覽圖時貼文字', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      final (h, pasted) = await open(tester);
      Future<void> controlV() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        await tester.pump();
      }

      // 截圖（Win＋Shift＋S）：只有點陣圖，原生那邊轉成 PNG。
      clip = _clip('', [('image.png', 'image/png', _png)], types: const ['CF_BITMAP', 'CF_DIB', 'CF_DIBV5']);
      await controlV();
      expect(calls.map((call) => call.method), contains('read'));
      expect(pasted, hasLength(1));
      expect(pasted.last.single.name, 'image.png');
      // Excel 拷貝儲存格：文字、HTML、RTF 與一張預覽圖，貼文字。
      clipboardText = '甲乙两格';
      clip = _clip(
        clipboardText,
        [('image.png', 'image/png', _png)],
        types: const ['CF_UNICODETEXT', 'HTML Format', 'Rich Text Format', 'CF_BITMAP', 'CF_DIB'],
      );
      await controlV();
      expect(pasted, hasLength(1));
      expect(h.controller.text, '看看甲乙两格');
      // 只有 HTML 沒有 RTF（瀏覽器拷貝一段帶圖的網頁）：文字不是網址時貼文字。
      clipboardText = '一段网页文字';
      clip = _clip(
        clipboardText,
        [('image.png', 'image/png', _png)],
        types: const ['HTML Format', 'CF_UNICODETEXT', 'PNG'],
      );
      await controlV();
      expect(pasted, hasLength(1));
      expect(h.controller.text, '看看甲乙两格一段网页文字');
      // Edge「复制图片」：PNG、HTML 與圖片網址，上傳圖片，不貼網址。
      clipboardText = 'https://example.com/cat.png';
      clip = _clip(
        clipboardText,
        [('image.png', 'image/png', _png)],
        types: const ['HTML Format', 'UniformResourceLocatorW', 'PNG', 'CF_UNICODETEXT'],
      );
      await controlV();
      expect(pasted, hasLength(2));
      // Word 拷貝內容只有一個網址的段落（RTF、沒有網址類型）：貼文字，不上傳預覽圖。
      clipboardText = 'https://example.com/doc';
      clip = _clip(
        clipboardText,
        [('image.png', 'image/png', _png)],
        types: const ['Rich Text Format', 'HTML Format', 'CF_UNICODETEXT', 'PNG'],
      );
      await controlV();
      expect(pasted, hasLength(2));
      expect(h.controller.text, '看看甲乙两格一段网页文字https://example.com/doc');
      // 檔案總管拷貝的檔案（CF_HDROP）：一律上傳，即使剪貼簿也帶著富文字與檔名。
      clipboardText = 'shot.png';
      clip = _clip(
        clipboardText,
        [('shot.png', 'image/png', _png)],
        types: const ['CF_HDROP', 'FileNameW', 'Shell IDList Array', 'HTML Format', 'CF_UNICODETEXT'],
      );
      await controlV();
      expect(pasted, hasLength(3));
      expect(pasted.last.single.name, 'shot.png');
      expect(h.controller.text, '看看甲乙两格一段网页文字https://example.com/doc');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('⌘V：不能輸入、會話畫面不收檔案時照常貼文字，不問原生那邊', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    try {
      await phone(tester);
      final h = Harness();
      await tester.pumpWidget(wrap(h.build(), Brightness.light));
      await tester.tap(find.byType(CupertinoTextField));
      await tester.pump();
      clipboardText = '只有字';
      clip = _clip('', [('image.png', 'image/png', _png)]);
      await commandV(tester);
      expect(calls.map((call) => call.method), isNot(contains('read')));
      expect(h.controller.text, '只有字');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('iPhone 的系統選單：會話畫面收檔案時一律給「粘贴」（剪貼簿只有截圖也能貼）', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    // 系統選單只在 iOS 16 起、引擎說支援時用（MediaQuery 的 supportsShowingSystemContextMenu）。
    tester.platformDispatcher.supportsShowingSystemContextMenu = true;
    addTearDown(tester.platformDispatcher.resetSupportsShowingSystemContextMenu);
    try {
      await phone(tester);
      Future<List<IOSSystemContextMenuItem>> menu({required bool files}) async {
        final h = Harness();
        await tester.pumpWidget(wrap(h.build(onPasteFiles: files ? (_) {} : null), Brightness.light));
        await tester.tap(find.byType(CupertinoTextField));
        await tester.enterText(find.byType(CupertinoTextField), '一句话');
        await tester.pump();
        tester.state<EditableTextState>(find.byType(EditableText)).selectAll(SelectionChangedCause.toolbar);
        await tester.pump();
        tester.state<EditableTextState>(find.byType(EditableText)).showToolbar();
        await tester.pump();
        final shown = tester.widgetList<SystemContextMenu>(find.byType(SystemContextMenu));
        final items = shown.isEmpty ? const <IOSSystemContextMenuItem>[] : shown.last.items;
        // 收起再換下一個（系統選單同時只能開一個）。
        tester.state<EditableTextState>(find.byType(EditableText)).hideToolbar();
        await tester.pump();
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        return items;
      }

      // 剪貼簿沒有文字：Flutter 原本不給「粘贴」。
      final plain = await menu(files: false);
      expect(plain.whereType<IOSSystemContextMenuItemPaste>(), isEmpty);
      expect(plain.whereType<IOSSystemContextMenuItemCopy>(), isNotEmpty);
      final withFiles = await menu(files: true);
      expect(withFiles.whereType<IOSSystemContextMenuItemPaste>(), hasLength(1));
      // 排在拷貝、剪切後面（系統選單原本的順序）。
      final at = withFiles.indexWhere((item) => item is IOSSystemContextMenuItemPaste);
      expect(
        withFiles
            .sublist(0, at)
            .every((item) => item is IOSSystemContextMenuItemCopy || item is IOSSystemContextMenuItemCut),
        isTrue,
      );
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('原生那邊交來的格式：太大的檔案沒有內容，資料夾、讀取錯誤與類型清單可正確解析', () {
    final clip = PasteFiles.decode({
      'text': 'x',
      'types': ['public.file-url', 'public.utf8-plain-text'],
      'files': [
        {'name': 'a.png', 'type': 'image/png', 'data': _png},
        {'name': 'big.mov', 'type': 'video/quicktime'},
        {'name': 'docs', 'type': '', 'directory': true},
        {'name': 'promised.zip', 'type': '', 'error': '读取拖入的文件超时'},
        'bad',
      ],
    });
    expect(clip.text, 'x');
    expect(clip.types, ['public.file-url', 'public.utf8-plain-text']);
    expect(clip.files.map((file) => file.name), ['a.png', 'big.mov', 'docs', 'promised.zip']);
    expect(clip.files[1].bytes, isNull);
    expect(clip.files[1].isDirectory, isFalse);
    expect(clip.files[1].error, isNull);
    expect(clip.files[2].isDirectory, isTrue);
    expect(clip.files[3].error, '读取拖入的文件超时');
  });
}
