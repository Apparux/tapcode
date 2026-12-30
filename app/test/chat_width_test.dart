// 對話寬度偏好與版面一致性測試：
// - 預設值為「跟随页面」（full），未選擇過與舊存檔值讀取時均換算為 full（不改寫存檔原值），選過「较宽」（wide）維持不變；
// - 設定 → 外觀 → 對話 → 寬度僅顯示「跟随页面」「较宽」兩項（順序固定），搜尋關鍵字與說明不再含舊選項；
// - 會話頁（SessionScreen）、團隊頁（TeamScreen）與會話欄翻看預覽（RowBrowseStage）三處對話欄寬度一致；
// - 右側欄打開且視窗較窄時，右上角搜尋圓鈕與右緣對話縮影不壓到正文文字。
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/settings_nav.dart' show SectionId, sections;
import 'package:tap_code/logic/transcript.dart' show AssistantEvent, TurnEvent, UserEvent;
import 'package:tap_code/logic/view_prefs.dart';
import 'package:tap_code/pages/row_browse.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/session/session_screen.dart';
import 'package:tap_code/pages/session/turn_rail.dart' show DeskTurnRail;
import 'package:tap_code/pages/settings/parts.dart' show SettingsSeg;
import 'package:tap_code/pages/team/team_page.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show MemoryStore, Server, Servers;
import 'package:tap_code/state/workspace.dart' show ServerSpace, Workspace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart' show testSans;
import 'reconnect_test.dart' show FakeApi;
import 'settings_test.dart' as settings_harness;

class _WidthApi extends FakeApi {
  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    if (path.startsWith('/teams/t1/timeline') || path.startsWith('/teams/t1/events')) {
      return <String, dynamic>{'events': <Object>[], 'more': false} as T;
    }
    if (path == '/teams/t1') {
      return <String, dynamic>{
        'id': 't1',
        'projectId': 'p1',
        'name': '读书笔记',
        'status': 'active',
        'createdAt': 1,
        'updatedAt': 1,
        'members': <Object>[
          {'id': 'm1', 'displayName': '统筹', 'role': 'leader', 'agent': 'claude', 'sessionId': 's-lead'},
        ],
      } as T;
    }
    return super.get<T>(path, wait: wait);
  }
}

class _WidthSpace extends ServerSpace {
  _WidthSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _WidthApi fake;

  @override
  Api get api => fake;
}

class _BrowseWorkspace extends Workspace {
  _BrowseWorkspace(this._space, this._sessions) : super(Servers(MemoryStore()));

  final ServerSpace _space;
  final List<Session> _sessions;

  @override
  List<ServerSpace> get spaces => [_space];

  @override
  List<Session> get sessions => _sessions;

  @override
  Session? session(String id) => _sessions.where((s) => s.id == id).firstOrNull;
}

final _s1 = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '会话一',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

final _s2 = Session.fromJson({
  'id': 's2',
  'projectId': 'p1',
  'name': '预览中的会话标题',
  'agent': 'claude',
  'createdAt': 2,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 2},
});

void main() {
  test('預設值與舊存檔值換算：未選過與舊值讀取均回傳 full 且不改寫原 Map，選過 wide 維持不變', () {
    final legacyValue =
        'read'
        'able';
    final raw = <String, Object?>{'chatWidth': legacyValue};
    final legacyPrefs = Prefs.memory(raw);
    expect(legacyPrefs.chatWidth, 'full');
    expect(raw['chatWidth'], legacyValue);

    expect(Prefs.memory().chatWidth, 'full');
    expect(Prefs.memory({'chatWidth': 'full'}).chatWidth, 'full');
    expect(Prefs.memory({'chatWidth': 'wide'}).chatWidth, 'wide');
  });

  testWidgets('設定 → 外觀 → 對話 → 寬度：僅有「跟随页面」「较宽」兩項且預設選中「跟随页面」', (tester) async {
    await settings_harness.open(tester, desktop: true, section: SectionId.appearance);

    final segFinder = find.byWidgetPredicate((w) => w is SettingsSeg<String> && w.label == '对话宽度');
    expect(segFinder, findsOneWidget);
    final seg = tester.widget<SettingsSeg<String>>(segFinder);
    expect(seg.options, const [('full', '跟随页面'), ('wide', '较宽')]);
    expect(seg.value, 'full');

    expect(find.text('跟随页面时，宽度随窗口与侧栏变化'), findsOneWidget);
    final removedLabel =
        '适'
        '中';
    expect(find.textContaining(removedLabel), findsNothing);

    final navItem = sections[SectionId.appearance]!.items.firstWhere((item) => item.id == 'chat-width');
    expect(navItem.keywords!.contains(removedLabel), isFalse);
    expect(navItem.keywords, contains('跟随页面'));
    expect(navItem.keywords, contains('较宽'));
  });

  testWidgets('三處對話欄一致：會話頁、團隊頁與會話欄翻看預覽在 full 與 wide 下算出相同欄寬與左緣', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    for (final mode in ['full', 'wide']) {
      final prefs = Prefs.memory({'chatWidth': mode});
      final viewData = const ViewPrefsData.defaults(touch: false);
      final configured = ViewPrefsData(
        uiSize: viewData.uiSize,
        chatSize: viewData.chatSize,
        chatFont: viewData.chatFont,
        enterSends: viewData.enterSends,
        keybar: viewData.keybar,
        mascots: viewData.mascots,
        chatWidth: prefs.chatWidth,
        shellDock: viewData.shellDock,
      );
      final space = _WidthSpace(_WidthApi());

      Widget wrapStage(Widget child) => MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, inner) => UiScale(
          touch: false,
          child: ViewPrefs(
            data: configured,
            child: TapThemeScope(brightness: Brightness.light, child: inner!),
          ),
        ),
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: 1008 * desktopPx, height: 860 * desktopPx, child: child),
        ),
      );

      // 1) 會話頁
      await tester.pumpWidget(
        wrapStage(
          SessionScreen(
            session: _s1,
            space: space,
            now: 10,
            waiting: 0,
            visible: false,
            prefs: prefs,
            onMenu: null,
            onMissing: (_) {},
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      final sessionCol = tester.widget<ChatColumn>(find.byType(ChatColumn)).width;

      // 2) 團隊頁
      await tester.pumpWidget(
        wrapStage(TeamScreen(teamId: 't1', space: space, prefs: prefs, onOpenSession: (_) {}, onArchived: () {})),
      );
      await tester.pump(const Duration(milliseconds: 250));
      final teamCol = tester.widget<ChatColumn>(find.byType(ChatColumn)).width;

      // 3) 會話欄按住記號翻看預覽（RowBrowseStage）：正文左緣與上述欄寬算出的左緣一致
      final browse = ValueNotifier<String?>('s2');
      addTearDown(browse.dispose);
      final workspace = _BrowseWorkspace(space, [_s1, _s2]);
      await tester.pumpWidget(
        wrapStage(
          RowBrowseStage(
            browse: browse,
            workspace: workspace,
            activeId: 's1',
            top: 0,
            digests: (changes: ChangeNotifier(), of: (_) => (ask: '第一句提问', reply: '第一句回复'), request: (_) {}),
            child: const SizedBox.expand(),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      final browseTitleRect = tester.getRect(find.text('预览中的会话标题'));
      final stageWidthLogical = 1008 * desktopPx;
      final expectedSideLogical = columnInset(stageWidthLogical, sessionCol, least: 32 * desktopPx) + 16 * desktopPx;
      final expectedTitleScreenLeft = expectedSideLogical * (14 / 13);

      expect(teamCol, closeTo(sessionCol, 0.01), reason: '$mode 模式下團隊頁與會話頁欄寬須完全一致');
      expect(browseTitleRect.left, closeTo(expectedTitleScreenLeft, 0.5), reason: '$mode 模式下翻看預覽正文左緣須與對話欄一致');
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('右側欄打開、視窗較窄時：右上角搜尋圓鈕與右緣縮影均不壓到文字', (tester) async {
    final feed = Fixed([
      UserEvent(uuid: 'u1', at: 1000, text: '请检查窄视窗下右侧栏展开后的正文留白与右上角搜索圆钮位置，确保第一轮气泡与长正文都不会被按钮或右缘缩影压住。'),
      AssistantEvent(uuid: 'a1', at: 2000, text: '已逐项核对右侧留白、顶部搜索圆钮避让以及右缘缩影的最小安全间距，所有段落均保持清晰可读且互不重叠。'),
      TurnEvent(at: 3000, ms: 2000),
      UserEvent(uuid: 'u2', at: 5000, text: '继续核对第二轮多行回复在窄栏中的右缘距离。'),
      AssistantEvent(uuid: 'a2', at: 6000, text: '第二轮回复同样保持在正文栏内，与右侧对话缩影之间保留充足间距。'),
      TurnEvent(at: 7000, ms: 2000),
    ]);

    // 視窗本身維持電腦版寬度（>= 768，確保 UiScale.mobileOf 為 false），內部對話區模擬扣除左側欄與右側欄後的窄欄（560 / 680 / 860）。
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    for (final paneWidth in [560.0, 680.0, 860.0]) {
      await tester.pumpWidget(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData(fontFamily: testSans),
          builder: (context, child) => UiScale(
            touch: false,
            child: ViewPrefs(
              data: const ViewPrefsData.defaults(touch: false),
              child: TapThemeScope(brightness: Brightness.light, child: child!),
            ),
          ),
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: paneWidth * desktopPx,
              height: 820 * desktopPx,
              child: LayoutBuilder(
                builder: (context, box) => ChatColumn(
                  width: chatColumn(box.maxWidth, ViewPrefs.of(context).chatWidth, px: desktopPx),
                  child: Conversation(
                    agent: 'claude',
                    feed: feed,
                    running: true,
                    live: false,
                    pending: false,
                    onMissing: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final searchBtn = find.bySemanticsLabel('搜索对话');
      expect(searchBtn, findsOneWidget);
      final searchRect = tester.getRect(searchBtn);

      final firstBubbleText = find.textContaining('请检查窄视窗下右侧栏展开后', findRichText: true);
      final firstReplyText = find.textContaining('已逐项核对右侧留白', findRichText: true);
      expect(firstBubbleText, findsOneWidget);
      expect(firstReplyText, findsOneWidget);

      final bubbleRect = tester.getRect(firstBubbleText);
      final replyRect = tester.getRect(firstReplyText);

      expect(
        searchRect.overlaps(bubbleRect),
        isFalse,
        reason: 'paneWidth=$paneWidth 時搜尋圓鈕 $searchRect 壓到了提問文字 $bubbleRect',
      );
      expect(
        searchRect.overlaps(replyRect),
        isFalse,
        reason: 'paneWidth=$paneWidth 時搜尋圓鈕 $searchRect 壓到了回覆文字 $replyRect',
      );

      expect(find.byType(DeskTurnRail), findsOneWidget);
      expect(
        replyRect.right,
        lessThanOrEqualTo(paneWidth - 32),
        reason: 'paneWidth=$paneWidth 時回覆正文右緣 ${replyRect.right} 侵入右緣縮影安全區',
      );
    }
    await tester.pumpWidget(const SizedBox());
  });
}
