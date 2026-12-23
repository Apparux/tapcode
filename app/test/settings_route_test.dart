// 設定的層級（pages/settings/settings.dart 的 _SettingsSplit、pushSection、pushLevel）：電腦上路徑由分類加上推進去的那一疊
// 算出來、吸在頂上，右邊是自動保存的狀態；手機上保存狀態吸在標題列下面。CLI 總覽的「对话解析」換到那一類（左邊跟著
// 換、手機返回回到設定首頁）；搜尋「思考强度」直接打開 CLI 的「模型」；晚到的推入代數對不上就不推。
import 'dart:ui' show Tristate;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/settings/settings.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/page_sheet.dart';

import 'settings_agent_test.dart' show agentAnswers;
import 'settings_test.dart' show fakeInfo, open, tapText;
import 'login_test.dart' show phone, wrap;

/// 讀得到設定檔的後端（「设置」那幾列與小頁面打得開）。
Object? _answers(String method, String path, Object? body) {
  if (method == 'GET' && path == '/info') return fakeInfo(capabilities: const {'agentFiles': true});
  return agentAnswers(method, path, body);
}

Finder _label(String label) => find.bySemanticsLabel(label);

double _centerY(WidgetTester tester, Finder finder) => tester.getRect(finder).center.dy;

/// 有沒有包在會捲的那一欄裡（吸頂的不在）。
bool _scrolls(Finder finder) => find.ancestor(of: finder, matching: find.byType(Scrollable)).evaluate().isNotEmpty;

Future<void> _openClaude(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel(RegExp('^Agent')).first);
  await tester.pumpAndSettle();
  await tester.tap(_label('Claude Code 的设置'));
  await tester.pumpAndSettle();
}

Future<void> _search(WidgetTester tester, String text) async {
  await tester.enterText(find.byType(EditableText).first, text);
  await tester.pumpAndSettle();
}

void main() {
  group('電腦', () {
    testWidgets('推進一層就是完整路徑：‹、Agent、目前這一頁排在同一行，點 Agent 回到分類', (tester) async {
      await open(tester, desktop: true, extra: _answers);
      await _openClaude(tester);
      expect(_label('返回上一层'), findsOneWidget);
      expect(_label('返回Agent'), findsOneWidget);
      expect(_centerY(tester, _label('返回Agent')), moreOrLessEquals(_centerY(tester, _label('返回上一层')), epsilon: 1));
      expect(find.text('运行与维护'), findsOneWidget);
      await tester.tap(_label('返回Agent'));
      await tester.pumpAndSettle();
      expect(_label('返回上一层'), findsNothing);
      expect(_label('Claude Code 的设置'), findsOneWidget);
    });

    testWidgets('CLI 總覽「设置」那幾列左邊有各自的圖示', (tester) async {
      await open(tester, desktop: true, extra: _answers);
      await _openClaude(tester);
      for (final (page, icon) in [
        ('connection', TapIcon.plug),
        ('model', TapIcon.brain),
        ('permissions', TapIcon.shieldCheck),
        ('env', TapIcon.codeXml),
        ('other', TapIcon.slidersHorizontal),
      ]) {
        expect(
          find.descendant(
            of: find.byKey(ValueKey('row:$page')),
            matching: find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == icon),
          ),
          findsOneWidget,
          reason: page,
        );
      }
    });

    testWidgets('小頁面的保存狀態排在路徑那一列的右邊，不跟著內容捲', (tester) async {
      await open(tester, desktop: true, extra: _answers);
      await _openClaude(tester);
      await tapText(tester, '模型');
      final status = find.text('更改自动保存至 settings.json');
      expect(status, findsOneWidget);
      expect(_scrolls(status), isFalse);
      expect(_scrolls(_label('返回上一层')), isFalse);
      expect(_centerY(tester, status), moreOrLessEquals(_centerY(tester, _label('返回上一层')), epsilon: 2));
      expect(tester.getRect(status).left, greaterThan(tester.getRect(_label('返回Claude Code')).right));
      // 路徑由分類與那一疊算出來：Agent › Claude Code › 模型。
      expect(_label('返回Agent'), findsOneWidget);
      expect(_label('返回Claude Code'), findsOneWidget);
      // 返回 CLI 總覽：沒有保存狀態，路徑剩 Agent。
      await tester.tap(_label('返回上一层'));
      await tester.pumpAndSettle();
      expect(status, findsNothing);
      expect(_label('返回Claude Code'), findsNothing);
      expect(find.text('运行与维护'), findsOneWidget);
    });

    testWidgets('CLI 總覽的「对话解析」換到那一類：左邊選中对话解析，路徑是 对话解析 › Claude Code', (tester) async {
      await open(tester, desktop: true, extra: _answers);
      await _openClaude(tester);
      await tapText(tester, 'v5 · 尚未体检');
      expect(_label('返回对话解析'), findsOneWidget);
      expect(_label('返回Agent'), findsNothing);
      expect(tester.getSemantics(find.bySemanticsLabel(RegExp('^对话解析')).first), isSemantics(isSelected: true));
      expect(tester.getSemantics(find.bySemanticsLabel(RegExp('^Agent')).first), isSemantics(isSelected: false));
      // 返回回到对话解析的清單（不是 Agent）。
      await tester.tap(_label('返回上一层'));
      await tester.pumpAndSettle();
      expect(_label('返回上一层'), findsNothing);
      expect(find.text('Claude Code 的设置'), findsNothing);
    });

    testWidgets('搜尋「思考强度」：每個 CLI 的「模型」各一筆，點了直接打開那一頁', (tester) async {
      await open(tester, desktop: true, extra: _answers);
      await _search(tester, '思考强度');
      expect(find.text('Claude Code · 模型'), findsOneWidget);
      expect(find.text('Codex · 模型'), findsOneWidget);
      await tester.tap(find.text('Claude Code · 模型'));
      await tester.pumpAndSettle();
      expect(_label('返回Agent'), findsOneWidget);
      expect(_label('返回Claude Code'), findsOneWidget);
      expect(find.text('更改自动保存至 settings.json'), findsOneWidget);
      // 同屬 Agent 的幾筆只有打開的那一筆算選中。
      bool selected(String small) =>
          tester.getSemantics(_label('Agent，$small')).flagsCollection.isSelected == Tristate.isTrue;
      expect(selected('Claude Code · 模型'), isTrue);
      expect(selected('Codex · 模型'), isFalse);
      // 返回一層是 Claude Code 的總覽：那一筆不再算選中。
      await tester.tap(_label('返回上一层'));
      await tester.pumpAndSettle();
      expect(find.text('运行与维护'), findsOneWidget);
      expect(selected('Claude Code · 模型'), isFalse);
    });

    testWidgets('等過以後才推入的：導航代數對不上就不推（等的時候換過分類或推進別的頁）', (tester) async {
      await open(tester, desktop: true, extra: _answers);
      await tester.tap(find.bySemanticsLabel(RegExp('^Agent')).first);
      await tester.pumpAndSettle();
      final list = tester.element(find.text('添加 CLI'));
      final stale = navEpochOf(list);
      expect(stale, isNotNull);
      await tester.tap(_label('Claude Code 的设置'));
      await tester.pumpAndSettle();
      final detail = tester.element(find.text('运行与维护'));
      expect(navEpochOf(detail), isNot(stale));
      await openLevel(detail, title: '晚到的一页', back: 'Claude Code', epoch: stale, builder: (_) => const Text('晚到'));
      await tester.pumpAndSettle();
      expect(find.text('晚到'), findsNothing);
      // 已經收起的那一頁也不推。
      expect(list.mounted, isFalse);
      await openLevel(list, title: '晚到的一页', back: 'Agent', builder: (_) => const Text('晚到'));
      await tester.pumpAndSettle();
      expect(find.text('晚到'), findsNothing);
      // 代數相同的照常推入。
      await openLevel(
        detail,
        title: '这一页',
        back: 'Claude Code',
        epoch: navEpochOf(detail),
        builder: (_) => const Text('推入'),
      );
      await tester.pumpAndSettle();
      expect(find.text('推入'), findsOneWidget);
    });
  });

  group('手機', () {
    testWidgets('小頁面的保存狀態吸在標題列下面，不跟著內容捲', (tester) async {
      await open(tester, extra: _answers);
      await tapText(tester, 'Agent');
      await tester.tap(_label('Claude Code 的设置'));
      await tester.pumpAndSettle();
      await tapText(tester, '模型');
      final status = find.text('更改自动保存至 settings.json');
      expect(status, findsOneWidget);
      expect(_scrolls(status), isFalse);
      expect(tester.getRect(status).top, greaterThan(tester.getRect(_label('返回Claude Code')).bottom));
    });

    testWidgets('CLI 總覽的「对话解析」換到那一類：返回依序是对话解析、設定首頁', (tester) async {
      await open(tester, extra: _answers);
      await tapText(tester, 'Agent');
      await tester.tap(_label('Claude Code 的设置'));
      await tester.pumpAndSettle();
      await tapText(tester, 'v5 · 尚未体检');
      expect(_label('返回对话解析'), findsOneWidget);
      await tester.tap(_label('返回对话解析'));
      await tester.pumpAndSettle();
      // 对话解析那一類：返回寫「设置」，按了回到首頁（Agent 那幾頁已收掉）。
      expect(_label('返回设置'), findsOneWidget);
      await tester.tap(_label('返回设置'));
      await tester.pumpAndSettle();
      expect(_label('返回设置'), findsNothing);
      expect(_label('返回Agent'), findsNothing);
      expect(find.text('运行与维护'), findsNothing);
    });

    testWidgets('搜尋「思考强度」點 Claude Code · 模型：依序推入 Agent、Claude Code、模型', (tester) async {
      await open(tester, extra: _answers);
      await _search(tester, '思考强度');
      await tester.tap(find.textContaining('Claude Code · 模型'));
      await tester.pumpAndSettle();
      expect(_label('返回Claude Code'), findsOneWidget);
      expect(find.text('更改自动保存至 settings.json'), findsOneWidget);
      await tester.tap(_label('返回Claude Code'));
      await tester.pumpAndSettle();
      expect(find.text('运行与维护'), findsOneWidget);
      await tester.tap(_label('返回Agent'));
      await tester.pumpAndSettle();
      expect(_label('Claude Code 的设置'), findsOneWidget);
    });
  });

  testWidgets('深處的一頁在標題下面寫出上面幾層', (tester) async {
    await phone(tester);
    await tester.pumpWidget(
      wrap(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => showPageSheet<void>(
              context,
              title: '中转站',
              back: '多组配置',
              path: 'Claude Code · 多组配置',
              builder: (_) => const SizedBox(),
            ),
            child: const Text('打开'),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    expect(find.text('中转站'), findsOneWidget);
    final path = find.text('Claude Code · 多组配置');
    expect(path, findsOneWidget);
    expect(tester.getRect(path).top, greaterThan(tester.getRect(find.text('中转站')).bottom - 1));
  });
}
