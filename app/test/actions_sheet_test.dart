// 「项目动作」（lib/pages/actions_sheet.dart）：截圖跟網頁端量的 actions 情境比（app/tool/spec/pages.mjs：兩個動作的總覽、
// 第二個動作那一頁、新动作），新增、改圖示、上移、刪除照假的後端收到的 tap-code.json 比；排著隊存的兩項不會加兩次。
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/pages/actions_sheet.dart';

import 'pages_fakes.dart';

const _initial = '''{
  "actions": [
    {
      "name": "开发",
      "command": "npm run dev"
    },
    {
      "name": "测试",
      "command": "npm test",
      "icon": "test"
    }
  ]
}
''';

/// 假的後端：tap-code.json 存了就換內容（版本跟著換）。
({PagesApi api, String Function() content}) actionsApi([String initial = _initial]) {
  var content = initial;
  var etag = 'a1';
  final api = PagesApi({
    'GET /sessions/s1/settings/actions': (uri, body) => {
      'path': '/var/tmp/tap-preview/flutter-pages/p/tap-code.json',
      'content': content,
      'etag': etag,
      'exists': content.isNotEmpty,
      'format': 'json',
    },
    'PUT /sessions/s1/settings/actions': (uri, body) {
      final request = body! as Map;
      if (request['etag'] != etag) return const ApiError('文件已被修改', 409);
      content = request['content'] as String;
      etag = '$etag+';
      return {'etag': etag};
    },
  });
  return (api: api, content: () => content);
}

Future<void> openActions(WidgetTester tester, PagesApi api, {Brightness brightness = Brightness.light}) async {
  await phone1x(tester);
  await tester.pumpWidget(
    pagesApp(
      Opener(
        open: (context) => showActionsSheet(context, api: api, sessionId: 's1'),
      ),
      brightness,
    ),
  );
  await tester.pumpAndSettle();
}

List<Object?> actionsIn(String content) => (jsonDecode(content) as Map)['actions'] as List<Object?>;

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('總覽與一個動作（${brightness.name}）', (tester) async {
      final (:api, content: _) = actionsApi();
      await openActions(tester, api, brightness: brightness);
      expect(find.text('npm run dev'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/actions_${brightness.name}.png'));
      await tester.tap(named('测试'));
      await tester.pumpAndSettle();
      expect(find.text('删除动作'), findsOneWidget);
      // 動作頁本身沒有深色專屬處理，只拍淺色（golden_tones.dart）。
      if (brightness == Brightness.light) {
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/actions_one_${brightness.name}.png'));
      }
    });
  }

  testWidgets('新动作：名稱、命令與圖示填好後點擊「创建」才存，點圖示不會提前提交或加兩次', (tester) async {
    final (:api, :content) = actionsApi();
    await openActions(tester, api);
    await tester.tap(named('添加动作'));
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/actions_new_light.png'));
    final fields = find.descendant(of: find.byType(ActionPage), matching: find.byType(EditableText));
    await tester.enterText(fields.at(0), '磁盘空间');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(api.sent('PUT', '/sessions/s1/settings/actions'), isEmpty);
    await tester.enterText(fields.at(1), 'df -hT /');
    // 填完命令接著點圖示：新建態只更新草稿，不會提前提交離開。
    await tester.tap(named('终端'));
    await tester.pumpAndSettle();
    expect(api.sent('PUT', '/sessions/s1/settings/actions'), isEmpty);
    await tester.ensureVisible(find.bySemanticsLabel('创建'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('创建'));
    await tester.pumpAndSettle();
    final list = actionsIn(content());
    expect(list, hasLength(3));
    expect(list.last, {'name': '磁盘空间', 'command': 'df -hT /', 'icon': 'terminal'});
    // 存好之後換成那一個的頁面（有上移、下移、刪除）。
    expect(find.text('删除动作'), findsOneWidget);
  });

  testWidgets('上移、刪除：照名稱找那一個，刪除需 0.6 秒後確認', (tester) async {
    final (:api, :content) = actionsApi();
    await openActions(tester, api);
    await tester.tap(named('测试'));
    await tester.pumpAndSettle();
    await tester.tap(named('上移'));
    await tester.pumpAndSettle();
    expect([for (final item in actionsIn(content())) (item! as Map)['name']], ['测试', '开发']);
    await tester.tap(named('删除动作'));
    await tester.pump();
    expect(find.text('确认删除动作「测试」？此操作不会影响正在运行的终端。'), findsOneWidget);
    // 0.6 秒防誤觸確認期間點擊不刪除。
    await tester.ensureVisible(find.bySemanticsLabel('确认删除'));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('确认删除'), warnIfMissed: false);
    await tester.pump();
    expect([for (final item in actionsIn(content())) (item! as Map)['name']], ['测试', '开发']);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('确认删除'));
    await tester.pumpAndSettle();
    expect([for (final item in actionsIn(content())) (item! as Map)['name']], ['开发']);
    // 刪掉了：回到總覽。
    expect(find.text('添加动作'), findsOneWidget);
  });

  testWidgets('名稱不對時寫原因、不存', (tester) async {
    final (:api, content: _) = actionsApi();
    await openActions(tester, api);
    await tester.tap(named('添加动作'));
    await tester.pumpAndSettle();
    final fields = find.descendant(of: find.byType(ActionPage), matching: find.byType(EditableText));
    await tester.enterText(fields.at(0), '测试');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('已存在同名动作'), findsOneWidget);
    expect(api.sent('PUT', '/sessions/s1/settings/actions'), isEmpty);
  });
}
