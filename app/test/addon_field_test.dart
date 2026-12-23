// 送給 CLI 的小欄位接上插件（lib/pages/session/addon_field.dart，網頁端 AddonField.tsx）：等你的卡片上「拒绝并说明」與提問的
// 「其他」也有繁體轉換的「转为繁体」（在欄位右邊，隔 6）與同步預覽（在欄位下面 6），開著「发送前自动转为繁体」時送出的是
// 轉好的字；截圖（淺色、深色，跟網頁端 measure.mjs 的 approval 情境 `DENY=` 比）。引擎在測試開始前建好（真的字典）。
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/addon_field.dart' show FieldAddons;
import 'package:tap_code/plugins/composer_addons.dart';
import 'package:tap_code/plugins/lang_convert/composer_addon.dart';
import 'package:tap_code/plugins/lang_convert/load.dart';
import 'package:tap_code/plugins/lang_convert/sync.dart';

import 'approval_test.dart' show Decided, ask, card, install;
import 'composer_test.dart' show phone;
import 'golden_tones.dart';
import 'login_test.dart' show wrap;

late ZhTwLoader loader;

/// 欄位上的插件：語言轉換（[settings] 換掉伺服器上的設定）。
FieldAddons _addons([ZhTwSettings? settings]) =>
    (controller, focus) => [
      LangConvertAddon(
        ComposerContext(agent: 'claude', controller: controller, focusNode: focus, sessionId: 's1', field: true),
        loader: loader,
      )..settings = settings ?? const ZhTwSettings(preview: true),
    ];

void main() {
  setUpAll(() async {
    loader = ZhTwLoader(read: () => File('assets/zhtw/zhtw.json').readAsString());
    await loader.load();
  });
  setUp(zhSessionOverrides.clear);

  testWidgets('拒绝并说明：「转为繁体」在欄位右邊、預覽在下面；開著發送前自動轉換時送出的是繁體', (tester) async {
    await phone(tester);
    final decided = <Decided>[];
    await tester.pumpWidget(
      wrap(
        card(
          install,
          decided,
          fieldAddons: _addons(const ZhTwSettings(preview: true, convertOnSend: {'claude': true})),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.bySemanticsLabel('拒绝并说明…'));
    await tester.pumpAndSettle();
    // 欄位的框（`.note-field`）：輸入框外面那一層。
    final field = find.ancestor(of: find.byType(EditableText), matching: find.byType(AnimatedContainer)).first;
    expect(find.bySemanticsLabel('拒绝并告诉 Claude Code 该怎么做'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), '别删依赖，改用简体写的命令');
    await tester.pump();
    await tester.pump();
    // approval-deny-phone-light.txt：欄位 [27,633 286.4×60]，「转为繁体」那一組 [319.4,647.3 55.6×31.6]，預覽 [27,699 348×29.3]。
    final box = tester.getRect(field);
    final convert = tester.getRect(find.bySemanticsLabel('转为繁体'));
    final more = tester.getRect(find.bySemanticsLabel('语言转换选项'));
    final preview = tester.getRect(
      find.ancestor(of: find.bySemanticsLabel('转成繁体后的样子'), matching: find.byType(SingleChildScrollView)).first,
    );
    expect(convert.left - box.right, moreOrLessEquals(6, epsilon: 0.2));
    expect(more.right - box.left, moreOrLessEquals(348, epsilon: 0.2));
    expect(box.width, moreOrLessEquals(286.4, epsilon: 0.2));
    expect(convert.center.dy, moreOrLessEquals(box.center.dy, epsilon: 0.2));
    expect(preview.top - box.bottom, moreOrLessEquals(6, epsilon: 0.2));
    expect(preview.left, moreOrLessEquals(box.left, epsilon: 0.2));
    expect(preview.width, moreOrLessEquals(348, epsilon: 0.2));
    await tester.tap(find.bySemanticsLabel('拒绝并发送'));
    await tester.pump();
    await tester.pump();
    expect(decided.single.message, '別刪依賴，改用簡體寫的命令');
  });

  testWidgets('提問的「其他」：寫的字送出前交給插件（開著發送前自動轉換時是繁體）', (tester) async {
    await phone(tester);
    final decided = <Decided>[];
    await tester.pumpWidget(
      wrap(
        card(ask, decided, fieldAddons: _addons(const ZhTwSettings(convertOnSend: {'claude': true}))),
        Brightness.light,
      ),
    );
    await tester.tap(find.bySemanticsLabel('其他，自己写回答'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('转为繁体'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), '用简体写的回答');
    await tester.pump();
    // 手機多題分步精靈：切至第 2 題後，第 1 題的「其他」欄位雖已卸載，送出時仍會套用語言轉換插件。
    await tester.tap(find.bySemanticsLabel('下一题'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('登录，账号与密码'));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('提交回答'));
    await tester.pump();
    await tester.pump();
    expect(decided.single.answers, {
      '用哪个数据库？': '用簡體寫的回答',
      '要哪些功能？': ['登录'],
    });
  });

  testWidgets('在欄位上切換「发送前自动转为繁体」：同一個會話的另一個欄位跟著變', (tester) async {
    await phone(tester);
    final decided = <Decided>[];
    await tester.pumpWidget(wrap(card(install, decided, fieldAddons: _addons()), Brightness.light));
    await tester.tap(find.bySemanticsLabel('拒绝并说明…'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('语言转换选项'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.bySemanticsLabel('发送前自动转为繁体'));
    await tester.pump();
    expect(zhSessionOverrides.of('s1'), isTrue);
    await tester.tapAt(const Offset(200, 20));
    await tester.pump();
    await tester.enterText(find.byType(EditableText), '别删依赖');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('拒绝并发送'));
    await tester.pump();
    await tester.pump();
    expect(decided.single.message, '別刪依賴');
  });

  for (final brightness in lightOnly) {
    testWidgets('拒绝并说明接上插件（${brightness.name}）', (tester) async {
      await phone(tester);
      await tester.pumpWidget(wrap(card(install, [], fieldAddons: _addons()), brightness));
      await tester.tap(find.bySemanticsLabel('拒绝并说明…'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), '别删依赖，改用简体写的命令');
      await tester.pump();
      await tester.pump();
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      await expectLater(
        find.byKey(const ValueKey('card')),
        matchesGoldenFile('goldens/approval_deny_zhtw_${brightness.name}.png'),
      );
    });
  }
}
