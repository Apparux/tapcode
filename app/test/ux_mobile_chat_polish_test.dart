// 針對四份互動／行動端／側欄／團隊體驗優化方案新增的核心行為補齊單元與元件回歸測試：
// 1. Markdown 行號解析 parsePreviewTarget（path:line、path:a-b、#La-Lb、file://）
// 2. iOS 拼音分隔符 U+2006 與全角 ＠ 提及匹配與替換（mentionAt / insertMention）
// 3. TouchHitPad 透明外擴觸控熱區且維持零排版高度變化
// 4. ContextMenuPlace 依軟鍵盤 viewInsetsBottom 限高並向上翻轉
// 5. KeyboardBarScope LIFO 註冊、切換停用與卸載自動清理
// 6. SliverScrollAnchor 在 AxisDirection.up 反轉清單上捲離底部 >48px 時穩住錨點、貼底時跟隨
// 7. Session.pendingApprovalCount 欄位解析與缺省預設值
// 8. SessionStream.wake() 斷線時立即重連且 reconnect() 重置世代不撞舊連線
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/api/stream.dart';
import 'package:tap_code/logic/mention.dart';
import 'package:tap_code/pages/session/conversation.dart' show LivePill;
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/work_dock.dart' show WorkDock;
import 'package:tap_code/platform/platform.dart' show TapSocket;
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart' show TapThemeScope;
import 'package:tap_code/ui/context_menu.dart' show ContextMenuPlace;
import 'package:tap_code/ui/controls.dart' show TouchHitPad;
import 'package:tap_code/ui/keyboard_bar.dart' show KeyboardBar, KeyboardBarAction, KeyboardBarScope;
import 'package:tap_code/ui/markdown.dart' show parsePreviewTarget;
import 'package:tap_code/ui/scroll_anchor.dart' show SliverScrollAnchor;

import 'composer_test.dart' show phone;
import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;

class _FakeSpace extends ServerSpace {
  _FakeSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final FakeApi fake;

  @override
  Api get api => fake;
}

class _FakeSocket implements TapSocket {
  final incoming = StreamController<Object>.broadcast();
  final sent = <Object>[];
  var closed = false;

  @override
  Stream<Object> get messages => incoming.stream;

  @override
  void add(Object data) => sent.add(data);

  @override
  Future<void> close() async {
    closed = true;
    if (!incoming.isClosed) await incoming.close();
  }
}

void main() {
  group('parsePreviewTarget（行號與行段解析）', () {
    test('支援 :line、:a-b、#La-Lb 與 file:// 前綴，純路徑行號為 null', () {
      expect(parsePreviewTarget('lib/app.dart'), (path: 'lib/app.dart', line: null, endLine: null));
      expect(parsePreviewTarget('lib/app.dart:42'), (path: 'lib/app.dart', line: 42, endLine: null));
      expect(parsePreviewTarget('lib/app.dart:42-60'), (path: 'lib/app.dart', line: 42, endLine: 60));
      expect(parsePreviewTarget('file:///repo/lib/app.dart#L12-L28'), (
        path: '/repo/lib/app.dart',
        line: 12,
        endLine: 28,
      ));
      expect(parsePreviewTarget('server/src/sessions.rs#L99'), (
        path: 'server/src/sessions.rs',
        line: 99,
        endLine: null,
      ));
    });
  });

  group('mentionAt / insertMention（iOS U+2006 與全角 ＠）', () {
    test('全角 ＠ 與夾帶 U+2006 的拼音查詢可正常匹配並完整替換', () {
      const draft = '请看 ＠a\u2006p\u2006p';
      final mention = mentionAt(draft, draft.length);
      expect(mention, isNotNull);
      expect(mention!.start, 3);
      expect(mention.query, 'app');

      final inserted = insertMention(draft, mention, 'lib/app.dart');
      expect(inserted.text, '请看 @lib/app.dart ');
      expect(inserted.caret, '请看 @lib/app.dart '.length);
    });
  });

  group('TouchHitPad（零排版變更透明外擴熱區）', () {
    testWidgets('enabled 為 true 時視覺維持 20×20 但 40×40 範圍內皆可命中；disabled 則不外擴', (tester) async {
      var taps = 0;
      Widget buildApp(bool enabled) => Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          child: TouchHitPad(
            enabled: enabled,
            minWidth: 40,
            minHeight: 40,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => taps++,
              child: const SizedBox(key: ValueKey('target'), width: 20, height: 20),
            ),
          ),
        ),
      );

      await tester.pumpWidget(buildApp(true));
      final rect = tester.getRect(find.byKey(const ValueKey('target')));
      expect(rect.size, const Size(20, 20));

      // 視覺矩形外 6px（仍在 40×40 擴展熱區內）應命中。
      await tester.tapAt(Offset(rect.right + 6, rect.center.dy));
      await tester.pump();
      expect(taps, 1);

      // 超出 40×40 範圍（右緣外 15px）不應命中。
      await tester.tapAt(Offset(rect.right + 15, rect.center.dy));
      await tester.pump();
      expect(taps, 1);

      // 停用外擴後，右緣外 6px 不再命中。
      await tester.pumpWidget(buildApp(false));
      await tester.tapAt(Offset(rect.right + 6, rect.center.dy));
      await tester.pump();
      expect(taps, 1);
    });
  });

  group('ContextMenuPlace（避讓軟鍵盤高度與向上翻轉）', () {
    test('viewInsetsBottom 覆蓋下方空間時高度受限並自動翻轉至錨點上方', () {
      final delegate = ContextMenuPlace(x: 20, y: 480, flipY: 440, dropdown: true, margin: 8, viewInsetsBottom: 320);
      final constraints = delegate.getConstraintsForChild(BoxConstraints.loose(const Size(390, 844)));
      expect(constraints.maxHeight, closeTo(844 - 320 - 16, 0.1));

      final pos = delegate.getPositionForChild(const Size(390, 844), const Size(200, 180));
      expect(pos.dy + 180, lessThanOrEqualTo(440 + 0.1));
      expect(pos.dy, greaterThanOrEqualTo(8));
    });
  });

  group('KeyboardBarScope（LIFO 快捷動作註冊與清理）', () {
    tearDown(KeyboardBar.resetActions);

    testWidgets('後掛載作用域優先顯示，停用或卸載後自動回退至前一個作用域', (tester) async {
      final outer = [KeyboardBarAction(id: 'cmd', label: '命令', shortLabel: '/ 命令', onTap: () {})];
      final inner = [KeyboardBarAction(id: 'paste', label: '粘贴', shortLabel: '粘贴', onTap: () {})];

      await tester.pumpWidget(
        KeyboardBarScope(
          actions: outer,
          child: KeyboardBarScope(actions: inner, child: const SizedBox.shrink()),
        ),
      );
      expect(KeyboardBar.actions.value.map((a) => a.id), ['paste']);

      // 內層停用時回退至外層。
      await tester.pumpWidget(
        KeyboardBarScope(
          actions: outer,
          child: KeyboardBarScope(actions: inner, active: false, child: const SizedBox.shrink()),
        ),
      );
      expect(KeyboardBar.actions.value.map((a) => a.id), ['cmd']);

      // 全部卸載後清空。
      await tester.pumpWidget(const SizedBox.shrink());
      expect(KeyboardBar.actions.value, isEmpty);
    });
  });

  group('SliverScrollAnchor（AxisDirection.up 倒排對話錨定）', () {
    testWidgets('捲離底端 >48px 時底部新增項目不推動視口內已讀項目；貼底時自動跟隨', (tester) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);
      var count = 20;
      late StateSetter setState;

      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 390,
            height: 400,
            child: StatefulBuilder(
              builder: (context, update) {
                setState = update;
                return CustomScrollView(
                  controller: controller,
                  reverse: true,
                  slivers: [
                    SliverScrollAnchor(
                      minScrollOffset: 48,
                      sliver: SliverList(
                        delegate: SliverChildBuilderDelegate(
                          (context, index) {
                            final id = count - 1 - index;
                            return SizedBox(key: ValueKey('msg:$id'), height: 60, child: Text('消息 $id'));
                          },
                          childCount: count,
                          findChildIndexCallback: (key) {
                            if (key is! ValueKey<String> || !key.value.startsWith('msg:')) return null;
                            final id = int.tryParse(key.value.substring(4));
                            if (id == null || id < 0 || id >= count) return null;
                            return count - 1 - id;
                          },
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
      await tester.pumpAndSettle();

      // 往上捲離底部 240px（超過 48px 門檻）。
      controller.jumpTo(240);
      await tester.pumpAndSettle();
      final beforeY = tester.getTopLeft(find.byKey(const ValueKey('msg:12'))).dy;

      // 底部追加 2 則新消息（+120px）：msg:12 應維持在原處，不被往上推走。
      setState(() => count = 22);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.byKey(const ValueKey('msg:12'))).dy, closeTo(beforeY, 0.5));

      // 回到底部（scrollOffset == 0 <= 48）再追加 1 則：最新項 msg:22 直接貼底可見。
      controller.jumpTo(0);
      await tester.pumpAndSettle();
      setState(() => count = 23);
      await tester.pumpAndSettle();
      expect(controller.offset, closeTo(0, 0.5));
      expect(find.byKey(const ValueKey('msg:22')), findsOneWidget);
    });
  });

  group('Session.pendingApprovalCount 與 SessionStream.wake/reconnect', () {
    test('Session JSON 正確解析 pendingApprovalCount，省略時為 0', () {
      final empty = Session.fromJson({'id': 's1', 'agent': 'claude', 'status': 'running', 'createdAt': 1});
      expect(empty.pendingApprovalCount, 0);

      final pending = Session.fromJson({
        'id': 's2',
        'agent': 'claude',
        'status': 'running',
        'createdAt': 1,
        'pendingApprovalCount': 3,
      });
      expect(pending.pendingApprovalCount, 3);
    });

    test('SessionStream.wake() 於斷線退避中立即重連；reconnect() 關閉舊連線並重開新連線', () async {
      final opened = <_FakeSocket>[];
      SessionStream.debugConnect = (url, timeout) async {
        final s = _FakeSocket();
        opened.add(s);
        return s;
      };
      addTearDown(() => SessionStream.debugConnect = null);

      final stream = SessionStream(address: 'http://127.0.0.1:3001', token: 'tok', session: 's1', onChanged: () {});
      addTearDown(stream.close);

      await Future<void>.delayed(Duration.zero);
      expect(opened, hasLength(1));

      // reconnect() 應關閉舊 socket 並立即建立新世代連線。
      stream.reconnect();
      await Future<void>.delayed(Duration.zero);
      expect(opened[0].closed, isTrue);
      expect(opened, hasLength(2));

      // 模擬 socket 斷開進入退避後，wake() 應取消退避立刻發起新連線。
      await opened[1].incoming.close();
      await Future<void>.delayed(Duration.zero);
      stream.wake();
      await Future<void>.delayed(Duration.zero);
      expect(opened, hasLength(3));
    });
  });

  group('手機端單會話（agy）工作膠囊與工作小卡並存', () {
    testWidgets('手機端 agy 會話在存在任務清單與工具步驟（WorkDock 顯示）時仍保留 LivePill 工作膠囊', (tester) async {
      await phone(tester);
      const baseNow = 1797780000000;
      final fake = FakeApi();
      fake.answer = (method, path) {
        if (method == 'GET' && path.startsWith('/sessions/s_agy/transcript')) {
          return {
            'parser': 1,
            'available': true,
            'agentSessionId': 'conv_agy_1',
            'start': 0,
            'cursor': 100,
            'size': 100,
            'more': false,
            'events': [
              {'kind': 'user', 'uuid': 'u1', 'at': baseNow - 8000, 'text': '排查工作胶囊'},
              {
                'kind': 'tasks',
                'at': baseNow - 6000,
                'items': [
                  {'id': '0', 'subject': '定位原因', 'status': 'completed'},
                  {'id': '1', 'subject': '验证手机端显示', 'status': 'in_progress'},
                ],
              },
              {
                'kind': 'tool',
                'uuid': 't1',
                'at': baseNow - 4000,
                'id': 'tool_1',
                'name': 'Bash',
                'summary': 'flutter test',
                'description': '运行回归测试',
              },
              {'kind': 'result', 'uuid': 'r1', 'at': baseNow - 2000, 'id': 'tool_1', 'ok': true, 'text': 'passed'},
            ],
          };
        }
        return const {'ok': true};
      };

      final session = Session.fromJson({
        'id': 's_agy',
        'projectId': 'p1',
        'title': '工作胶囊回归',
        'agent': 'agy',
        'agentSessionId': 'conv_agy_1',
        'createdAt': baseNow - 10000,
        'status': 'running',
        'cli': {'state': 'busy', 'since': baseNow - 8000},
      });
      final space = _FakeSpace(fake);
      addTearDown(space.dispose);

      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans, brightness: Brightness.light),
          builder: (context, child) => TapThemeScope(
            brightness: Brightness.light,
            child: DefaultTextStyle.merge(
              style: const TextStyle(fontFamily: testSans),
              child: child!,
            ),
          ),
          home: SessionScreen(
            session: session,
            space: space,
            now: baseNow,
            waiting: 0,
            visible: false,
            onMenu: () {},
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.byType(WorkDock), findsOneWidget);
      expect(find.byType(LivePill), findsOneWidget);
      final dockRect = tester.getRect(find.byType(WorkDock));
      final pillRect = tester.getRect(find.byType(LivePill));
      expect(dockRect.top - pillRect.bottom, closeTo(2, 0.5));

      await tester.pumpWidget(const SizedBox.shrink());
    });
  });
}
