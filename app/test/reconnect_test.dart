// 重新連線與恢復：輸入卡上方的重新連接提示（pages/session/reconnect_note.dart）、會話結束卡片在重新連接時寫的字與「恢复」
// （pages/session/session_screen.dart 的 EndedCard），以及新的執行接替舊的時畫面上方的提示（ui/git_notice.dart）。
// 位置與字跟網頁端量的比（app/tool/spec/measure.mjs 的 reconnect-* 情境，手機 402 寬）；點了送出的請求照假的後端收到的比。
import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/pages/session/reconnect_note.dart';
import 'package:tap_code/pages/session/session_screen.dart' show EndedCard;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/controls.dart' show Spinner, TapButton, mix;
import 'package:tap_code/ui/icon.dart' show TapIconView;
import 'package:tap_code/ui/git_notice.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;
import 'golden_tones.dart';
import 'login_test.dart' show enabled, phone, wrap;
import 'press_test.dart' show fillOf, glyphOf, pressOn;

/// 假的後端：記下收到的請求（方法、路徑、等多久），照 [answer] 回；[hold] 沒完成前先不回（看送出中的樣子）。
class FakeApi extends Api {
  FakeApi() : super('http://fake');

  final requests = <(String, String)>[];
  final postBodies = <(String, Object?)>[];
  final waits = <Duration>[];
  Object? Function(String method, String path)? answer;
  Completer<void>? hold;

  Future<T> _call<T>(String method, String path) async {
    requests.add((method, path));
    if (hold != null) await hold!.future;
    final result = answer?.call(method, path) ?? const {'ok': true};
    if (result is ApiError) throw result;
    // 照真的後端一樣經過 JSON，型別才會是 Map<String, dynamic>。
    return jsonDecode(jsonEncode(result)) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) {
    postBodies.add((path, body));
    waits.add(wait);
    return _call<T>('POST', path);
  }

  @override
  Future<T> delete<T>(String path) => _call<T>('DELETE', path);

  /// 收到的上傳（檔名、大小、類型）：存成 `.tap-code/uploads/<檔名去掉副檔名>-1a2b3c.<副檔名>`（後端加的標記）。
  final uploads = <({String name, int size, String? type})>[];

  @override
  Future<String> upload(String session, String name, List<int> bytes, {String? type}) async {
    requests.add(('POST', '/sessions/$session/uploads'));
    uploads.add((name: name, size: bytes.length, type: type));
    final dot = name.lastIndexOf('.');
    final stem = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    return '.tap-code/uploads/$stem-1a2b3c$ext';
  }
}

/// 網頁端量的會話：執行中、CLI 空著、Agent 的設定改了（c2）。
Session make([Json patch = const {}]) => Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '',
  'agent': 'claude',
  'createdAt': 1,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
  'reconnect': {'config': 'c2'},
  ...patch,
});

Json cli(String state, {bool shells = false}) => {'state': state, 'since': 1, 'shells': shells};

/// 量網頁端的幾個情境（measure.mjs 的 RECONNECT），照順序疊成一張截圖。
final scenes = <String, Session>{
  'ready': make(),
  'updated': make({
    'reconnect': {
      'updated': {'from': '2.1.310', 'to': '2.1.321'},
    },
  }),
  'working': make({'cli': cli('busy')}),
  'pending': make({
    'reconnect': {'config': 'c2', 'pending': true},
    'cli': cli('busy'),
  }),
  'pending-idle': make({
    'reconnect': {'config': 'c2', 'pending': true},
  }),
  'held': make({
    'reconnect': {'config': 'c2', 'pending': true},
    'cli': cli('idle', shells: true),
  }),
  'running': make({
    'reconnect': {'config': 'c2', 'pending': true, 'running': true},
  }),
  'failed': make({
    'reconnect': {'config': 'c2', 'error': 'CLI 迟迟没有结束，没能重新连接'},
  }),
};

const shot = ValueKey('reconnect-shot');

/// 輸入區（`.dock`，手機上四周留 6）裡的一則提示；底色照主題。
Widget dock(Widget child) => Builder(
  builder: (context) => ColoredBox(
    color: TapTheme.colorsOf(context).bg,
    child: Padding(padding: const EdgeInsets.fromLTRB(6, 6, 6, 0), child: child),
  ),
);

class Harness {
  final api = FakeApi();
  final replaced = <Session>[];
  var dismissed = 0;

  Widget note(Session session, {bool ignored = false, bool disabled = false}) => Align(
    alignment: Alignment.topCenter,
    child: dock(
      ReconnectNote(
        session: session,
        api: api,
        dismissed: ignored,
        onDismiss: () => dismissed++,
        onReplaced: replaced.add,
        disabled: disabled,
      ),
    ),
  );
}

Finder get _note => find.byType(ReconnectNote);

/// 提示的框（不含下面 6 的外距）。
Rect noteBox(WidgetTester tester) =>
    tester.getRect(find.descendant(of: _note, matching: find.byType(DecoratedBox)).first);

/// 提示裡的字（加粗的與後面的接在一起）。
String noteText(WidgetTester tester) =>
    tester.widget<RichText>(find.descendant(of: _note, matching: find.byType(RichText)).first).text.toPlainText();

void main() {
  for (final brightness in lightOnly) {
    testWidgets('重新連接的提示，每一步（${brightness.name}）', (tester) async {
      await phone(tester);
      final h = Harness();
      await tester.pumpWidget(
        wrap(
          Align(
            alignment: Alignment.topCenter,
            child: RepaintBoundary(
              key: shot,
              child: SizedBox(
                width: 402,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final session in scenes.values)
                      dock(
                        ReconnectNote(
                          session: session,
                          api: h.api,
                          dismissed: false,
                          onDismiss: () {},
                          onReplaced: (_) {},
                        ),
                      ),
                    const SizedBox(height: 6),
                  ],
                ),
              ),
            ),
          ),
          brightness,
        ),
      );
      // 正在重新連接的那一則在轉圈：不等動畫停，照固定的時刻截。
      await tester.pump(const Duration(milliseconds: 300));
      await expectLater(find.byKey(shot), matchesGoldenFile('goldens/reconnect_${brightness.name}.png'));
    });
  }

  testWidgets('手機窄屏：框 390 寬，訊息與按鈕改為上下堆疊（不壓縮換行），按鈕靠右；失敗時換成紅的', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.note(make()), Brightness.light));
    await tester.pump();
    final box = noteBox(tester);
    // 手機窄屏（內容寬 < 440）：訊息兩行高 36 + 間距 6 + 按鈕列 31.6 + 上下內距 10 + 框 2 ≈ 85.6。
    expect(box.left, 6);
    expect(box.width, 390);
    expect(box.height, closeTo(85.6, 1.5));
    final text = tester.getRect(find.descendant(of: _note, matching: find.byType(RichText)).first);
    expect(text.left - box.left, closeTo(38 - 6, 0.01));
    expect(text.height, closeTo(36, 0.5));
    final button = tester.getRect(find.text('重新连接'));
    expect(button.top, greaterThanOrEqualTo(text.bottom));
    expect(button.right, closeTo(363 - 8, 1));
    final dismiss = tester.getRect(find.bySemanticsLabel('忽略，这次不重新连接'));
    expect(dismiss.size, const Size(26, 26));
    expect(dismiss.left, closeTo(365, 0.5));
    final icon = tester.getRect(find.descendant(of: _note, matching: find.byType(TapIconView)).first);
    expect(icon.top - box.top, closeTo(1 + 5 + 2.7857, 0.01));
    // 一行訊息（排定了、CLI 空著）：一行 18 + 間距 6 + 按鈕列 31.6 + 上下內距 10 + 框 2 ≈ 67.6。
    await tester.pumpWidget(wrap(h.note(scenes['pending-idle']!), Brightness.light));
    await tester.pump();
    expect(noteBox(tester).height, closeTo(67.6, 1.5));
    final colors = TapColors.light;
    final decoration =
        tester.widget<Container>(find.descendant(of: _note, matching: find.byType(Container)).first).decoration!
            as BoxDecoration;
    expect(decoration.color, colors.brandSoft);
    await tester.pumpWidget(wrap(h.note(scenes['failed']!), Brightness.light));
    await tester.pump();
    final failed =
        tester.widget<Container>(find.descendant(of: _note, matching: find.byType(Container)).first).decoration!
            as BoxDecoration;
    expect(failed.color, mix(colors.destructive, 0.07, const Color(0x00000000)));
  });

  // 網頁端 `.icon-button:active`：「忽略」按住時 --muted 的底、--fg 的 ×，觸控也有；以前按著不變色。
  testWidgets('按著「忽略」時 --muted 的底、--fg 的 ×，手指滑走就退、不忽略', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.note(make()), Brightness.light));
    await tester.pump();
    const c = TapColors.light;
    final dismiss = find.bySemanticsLabel('忽略，这次不重新连接');
    expect(fillOf(tester, dismiss), isNull);
    expect(glyphOf(tester, dismiss), c.mutedFg);
    final gesture = await pressOn(tester, dismiss, touch: true);
    expect(fillOf(tester, dismiss), c.muted);
    expect(glyphOf(tester, dismiss), c.fg);
    await gesture.cancel();
    await tester.pump();
    expect(fillOf(tester, dismiss), isNull);
    expect(glyphOf(tester, dismiss), c.mutedFg);
    expect(dismiss, findsOneWidget);
  });

  testWidgets('做完了按「重新连接」：送出重新連接，換上回來的新會話', (tester) async {
    await phone(tester);
    final h = Harness();
    h.api.answer = (method, path) => {
      'session': {
        'id': 's2',
        'projectId': 'p1',
        'title': '',
        'agent': 'claude',
        'createdAt': 2,
        'status': 'running',
        'replaces': 's1',
      },
    };
    await tester.pumpWidget(wrap(h.note(make()), Brightness.light));
    expect(noteText(tester), 'Agent 配置已更改：此会话仍在使用旧的配置，重新连接后改用新的配置并继续这段对话');
    await tester.tap(find.text('重新连接'));
    await tester.pump();
    expect(h.api.requests, [('POST', '/sessions/s1/reconnect')]);
    // 後端要先結束舊的 CLI 再開新的：等得比一般的請求久。
    expect(h.api.waits.single, reconnectWait);
    expect([for (final session in h.replaced) session.id], ['s2']);
    expect(h.replaced.single.replaces, 's1');
  });

  testWidgets('送出中寫「正在重新连接…」、沒有按鈕；還在工作的只排定（不換）', (tester) async {
    await phone(tester);
    final h = Harness();
    h.api.hold = Completer();
    h.api.answer = (method, path) => {'pending': true};
    await tester.pumpWidget(wrap(h.note(make({'cli': cli('busy')})), Brightness.light));
    expect(noteText(tester), 'Agent 配置已更改：正在工作，这一轮完成后才能重新连接');
    await tester.tap(find.text('完成后重新连接'));
    await tester.pump();
    expect(noteText(tester), '正在重新连接…');
    expect(find.text('完成后重新连接'), findsNothing);
    expect(find.bySemanticsLabel('忽略，这次不重新连接'), findsNothing);
    h.api.hold!.complete();
    await tester.pump();
    await tester.pump();
    expect(h.api.requests, [('POST', '/sessions/s1/reconnect')]);
    expect(h.replaced, isEmpty);
    // 後端排定了（下一次推來的會話帶著 pending）：寫「这一轮完成后重新连接」，可以取代。
    await tester.pumpWidget(
      wrap(
        h.note(
          make({
            'reconnect': {'config': 'c2', 'pending': true},
            'cli': cli('busy'),
          }),
        ),
        Brightness.light,
      ),
    );
    expect(noteText(tester), '这一轮完成后重新连接，不打断当前的工作，改用新的配置并继续这段对话');
    await tester.tap(find.text('取消'));
    await tester.pump();
    expect(h.api.requests.last, ('DELETE', '/sessions/s1/reconnect'));
  });

  testWidgets('沒成功：寫出原因、變成紅的，按鈕換成「重试」', (tester) async {
    await phone(tester);
    final h = Harness();
    h.api.answer = (method, path) => const ApiError('会话不在运行，用「恢复」接着做', 400);
    await tester.pumpWidget(wrap(h.note(make()), Brightness.light));
    await tester.tap(find.text('重新连接'));
    await tester.pump();
    await tester.pump();
    expect(noteText(tester), '重新连接失败：会话不在运行，用「恢复」接着做');
    expect(find.text('重试'), findsOneWidget);
    final decoration =
        tester.widget<Container>(find.descendant(of: _note, matching: find.byType(Container)).first).decoration!
            as BoxDecoration;
    expect(decoration.color, mix(TapColors.light.destructive, 0.07, const Color(0x00000000)));
    // 再試一次就清掉上一次的原因。
    h.api.answer = (method, path) => {'pending': true};
    await tester.tap(find.text('重试'));
    await tester.pump();
    await tester.pump();
    expect(h.api.requests.length, 2);
    expect(noteText(tester), startsWith('Agent 配置已更改'));
  });

  testWidgets('忽略這一次：做完了、還在工作時不再提示；排定的、正在做的照樣提示', (tester) async {
    await phone(tester);
    final h = Harness();
    await tester.pumpWidget(wrap(h.note(make()), Brightness.light));
    await tester.tap(find.bySemanticsLabel('忽略，这次不重新连接'));
    expect(h.dismissed, 1);
    await tester.pumpWidget(wrap(h.note(make(), ignored: true), Brightness.light));
    expect(find.byType(RichText), findsNothing);
    await tester.pumpWidget(wrap(h.note(make({'cli': cli('busy')}), ignored: true), Brightness.light));
    expect(find.byType(RichText), findsNothing);
    await tester.pumpWidget(wrap(h.note(scenes['pending']!, ignored: true), Brightness.light));
    expect(noteText(tester), startsWith('这一轮完成后重新连接'));
    expect(reconnectShown(make(), dismissed: true), isFalse);
    expect(reconnectShown(scenes['pending']!, dismissed: true), isTrue);
    expect(reconnectShown(make({'status': 'exited'}), dismissed: false), isFalse);
  });

  testWidgets('輸入權在別台：重新連接、取消按不下，忽略照樣可以', (tester) async {
    await phone(tester);
    final h = Harness();
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(wrap(h.note(make(), disabled: true), Brightness.light));
    expect(enabled(tester, '重新连接'), isFalse);
    await tester.tap(find.text('重新连接'));
    await tester.pump();
    expect(h.api.requests, isEmpty);
    await tester.tap(find.bySemanticsLabel('忽略，这次不重新连接'));
    expect(h.dismissed, 1);
    semantics.dispose();
  });

  group('會話結束的卡片', () {
    Widget card({
      Json patch = const {},
      String label = '恢复这段对话',
      bool launching = false,
      int queued = 0,
      List<QueuedMessage> teamQueued = const [],
      VoidCallback? onRestore,
    }) {
      final session = make({'status': 'exited', ...patch});
      // 輸入區裡的卡片撐滿一列（402 寬的手機左右各留 6）。
      return Align(
        alignment: Alignment.bottomCenter,
        child: SizedBox(
          width: 402,
          child: dock(
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: EndedCard(
                status: session.status,
                exitCode: 0,
                agent: session.agent,
                queued: queued,
                teamQueued: teamQueued,
                reconnect: session.reconnect,
                label: label,
                launching: launching,
                onRestore: onRestore ?? () {},
                onNew: () {},
              ),
            ),
          ),
        ),
      );
    }

    for (final brightness in lightOnly) {
      testWidgets('重新連接時的三種（${brightness.name}）', (tester) async {
        await phone(tester);
        await tester.pumpWidget(
          wrap(
            Align(
              alignment: Alignment.topCenter,
              child: RepaintBoundary(
                key: shot,
                child: SizedBox(
                  width: 402,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    // 輸入區裡的卡片撐滿一列（網頁端的 `.ended` 是區塊）。
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final reconnect in [
                        {'running': true},
                        {'done': true},
                        {'error': '新的 CLI 一启动就结束了，到它的终端看看原因，改好 Agent 设置后用「恢复」接着做'},
                      ])
                        dock(
                          EndedCard(
                            status: 'exited',
                            exitCode: 0,
                            agent: 'claude',
                            queued: 0,
                            reconnect: SessionReconnect.fromJson(reconnect),
                            label: '恢复这段对话',
                            onRestore: () {},
                            onNew: () {},
                          ),
                        ),
                      const SizedBox(height: 6),
                    ],
                  ),
                ),
              ),
            ),
            brightness,
          ),
        );
        await tester.pumpAndSettle();
        await expectLater(find.byKey(shot), matchesGoldenFile('goldens/ended_reconnect_${brightness.name}.png'));
      });
    }

    testWidgets('正在重新連接、已經換好：只寫一句，不給「恢复」', (tester) async {
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          card(
            patch: {
              'reconnect': {'running': true},
            },
          ),
          Brightness.light,
        ),
      );
      expect(find.text('正在重新连接…'), findsOneWidget);
      expect(find.text('恢复这段对话'), findsNothing);
      // 網頁端：一行字的卡片高 48.8（行高 18.8，這裡取整數是 19）。
      expect(tester.getSize(find.byType(EndedCard)), within(distance: 0.5, from: const Size(390, 48.8)));
      await tester.pumpWidget(
        wrap(
          card(
            patch: {
              'reconnect': {'done': true},
            },
          ),
          Brightness.light,
        ),
      );
      expect(find.text('已重新连接，正在打开接续会话…'), findsOneWidget);
      expect(find.text('新会话'), findsNothing);
    });

    testWidgets('重新連接沒成功：寫出原因，照樣可以恢復；排隊的訊息照恢復的字寫', (tester) async {
      await phone(tester);
      var restored = 0;
      await tester.pumpWidget(
        wrap(
          card(
            patch: {
              'reconnect': {'error': '执行机器上找不到 CLI，先在「设置 → Agent」改好程序路径'},
            },
            label: '继续最近的对话',
            queued: 2,
            onRestore: () => restored++,
          ),
          Brightness.light,
        ),
      );
      expect(
        find.text('会话已结束（退出码 0）。 重新连接没成功：执行机器上找不到 CLI，先在「设置 → Agent」改好程序路径。 排队的 2 条消息没有发出，继续最近的对话后可以在队列里重发。'),
        findsOneWidget,
      );
      await tester.tap(find.text('继续最近的对话'));
      expect(restored, 1);
    });

    // 「排队的 N 条」只算使用者的；Tap-Code 自動送的另外寫。
    testWidgets('結束時沒送出的：使用者的寫「排队的 N 条」，自動送的團隊通知另外寫', (tester) async {
      await phone(tester);
      await tester.pumpWidget(
        wrap(
          card(
            queued: 1,
            teamQueued: const [
              QueuedMessage(id: 'n1', text: '通知', at: 1, source: 'team', teamKind: 'notice'),
              QueuedMessage(id: 'n2', text: '通知', at: 1, teamNotice: true),
            ],
          ),
          Brightness.light,
        ),
      );
      expect(find.text('会话已结束（退出码 0）。 排队的 1 条消息没有发出，恢复这段对话后可以在队列里重发。 团队通知 2 条尚未送达。'), findsOneWidget);
    });

    // 電腦上內距 14 須按 CSS 像素換算（15.1）。網頁端量的（1280×860，對話欄 786.2 寬）：
    // 卡片 382.9,753.8 高 96.3，字 397.9,768.8，按鈕 397.9,801 高 34，「新会话」在 542.9（隔 8）。
    testWidgets('電腦：內距 14、字與按鈕隔 12、按鈕隔 8、圖示 16 與 15 都是 CSS 像素', (tester) async {
      tester.view.physicalSize = const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        wrap(
          UiScale(
            touch: false,
            // 輸入區裡的卡片高度照內容（外面不限高）。
            child: Align(
              alignment: Alignment.topLeft,
              child: SingleChildScrollView(
                child: SizedBox(
                  width: 786.2 * desktopPx,
                  child: EndedCard(
                    status: 'exited',
                    exitCode: 0,
                    agent: 'claude',
                    queued: 0,
                    label: '恢复这段对话',
                    onRestore: () {},
                    onNew: () {},
                  ),
                ),
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      final card = tester.getRect(find.byType(EndedCard));
      final text = tester.getRect(find.text('会话已结束（退出码 0）。'));
      Finder button(String label) => find.ancestor(of: find.text(label), matching: find.byType(TapButton)).first;
      final restore = tester.getRect(button('恢复这段对话'));
      final fresh = tester.getRect(button('新会话'));
      expect(text.left - card.left, closeTo(15, 0.01));
      expect(text.top - card.top, closeTo(15, 0.01));
      expect(restore.left - card.left, closeTo(15, 0.01));
      expect(restore.top - text.bottom, closeTo(12, 0.01));
      expect(restore.height, closeTo(34, 0.01));
      expect(fresh.left - restore.right, closeTo(8, 0.01));
      expect(card.bottom - restore.bottom, closeTo(15, 0.01));
      // 一行字網頁端 20.3、App 的行高取整數是 20.5：整張 96.3 對 96.5。
      expect(card.height, closeTo(96.3, 0.3));
      Rect glyph(String label) =>
          tester.getRect(find.descendant(of: button(label), matching: find.byType(TapIconView)).first);
      expect(glyph('恢复这段对话').width, closeTo(16, 0.01));
      expect(glyph('新会话').width, closeTo(15, 0.01));
      // 陰影（`--shadow-float`）的位移、模糊、擴散也照 CSS 像素。
      final box = tester.widget<Container>(
        find.descendant(of: find.byType(EndedCard), matching: find.byType(Container)).first,
      );
      final shadows = (box.decoration! as BoxDecoration).boxShadow!;
      final expected = TapShadows.light.shadowFloat;
      for (final (index, shadow) in shadows.indexed) {
        expect(shadow.offset.dy, closeTo(expected[index].offset.dy * desktopPx, 0.001));
        expect(shadow.blurRadius, closeTo(expected[index].blurRadius * desktopPx, 0.001));
        expect(shadow.spreadRadius, closeTo(expected[index].spreadRadius * desktopPx, 0.001));
      }
    });

    testWidgets('恢復送出中：按鈕轉圈、按不下', (tester) async {
      await phone(tester);
      var restored = 0;
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(wrap(card(launching: true, onRestore: () => restored++), Brightness.light));
      expect(enabled(tester, '恢复这段对话'), isFalse);
      await tester.tap(find.text('恢复这段对话'));
      expect(restored, 0);
      expect(find.byType(Spinner), findsOneWidget);
      semantics.dispose();
    });
  });

  group('畫面上方的提示', () {
    const noticeShot = ValueKey('notice-shot');

    const home = ValueKey('notice-home');

    Widget app(Brightness brightness) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: testSans, brightness: brightness),
      // 提示畫在最上層的 Overlay（Navigator 的）：截圖的範圍要包住它。
      builder: (context, child) => RepaintBoundary(
        key: noticeShot,
        child: TapThemeScope(brightness: brightness, child: child!),
      ),
      home: Builder(
        builder: (context) =>
            ColoredBox(key: home, color: TapTheme.colorsOf(context).bg, child: const SizedBox.expand()),
      ),
    );

    Finder pill(String text) => find.text(text);

    for (final brightness in lightOnly) {
      testWidgets('接替時的提示（${brightness.name}）', (tester) async {
        await phone(tester);
        await tester.pumpWidget(app(brightness));
        showGitNotice(tester.element(find.byKey(home)), '已用新的配置重新连接，对话接着来');
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await expectLater(find.byKey(noticeShot), matchesGoldenFile('goldens/notice_${brightness.name}.png'));
        // 3.2 秒後淡掉、拿掉。
        await tester.pump(const Duration(milliseconds: 3200));
        await tester.pump(const Duration(milliseconds: 300));
        expect(pill('已用新的配置重新连接，对话接着来'), findsNothing);
      });
    }

    testWidgets('上緣 58、左右置中、高 36（網頁端 35.5）；最多疊三條，錯誤的留 6 秒', (tester) async {
      await phone(tester);
      await tester.pumpWidget(app(Brightness.light));
      final at = tester.element(find.byKey(home));
      showGitNotice(at, '已用新的配置重新连接，对话接着来');
      // 第一格放上去、動畫從下一格開始走。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final text = tester.getRect(pill('已用新的配置重新连接，对话接着来'));
      // 網頁端：[90, 58, 222×35.5]，左右留白 14、上下 8 加框 1。
      expect(text.top, closeTo(58 + 1 + 8, 0.5));
      expect(text.center.dx, closeTo(201, 0.5));
      expect(text.width + 30, closeTo(222, 3));
      for (final line in ['第二条', '第三条', '第四条']) {
        showGitNotice(at, line);
      }
      showGitNotice(at, '推送失败', error: true);
      await tester.pump(const Duration(milliseconds: 300));
      expect(pill('已用新的配置重新连接，对话接着来'), findsNothing);
      expect(pill('第二条'), findsNothing);
      expect(tester.getRect(pill('第四条')).top - tester.getRect(pill('第三条')).top, closeTo(36 + 6, 0.5));
      await tester.pump(const Duration(milliseconds: 3500));
      expect(pill('第四条'), findsNothing);
      expect(pill('推送失败'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 3000));
      expect(pill('推送失败'), findsNothing);
    });
  });

  test('重新連接換上的新會話先放進那台的清單；事件先送來的那一份留著（主題不被沒有主題的蓋掉），照樣通知', () {
    final space = ServerSpace(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));
    var notified = 0;
    space.addListener(() => notified++);
    space.sessions = [make()];
    space.addSession(make({'id': 's2', 'replaces': 's1', 'createdAt': 2}));
    expect([for (final session in space.sessions) session.id], ['s2', 's1']);
    // 事件連線先送來新會話的快照（帶著主題），重新連接的接口才回來（存著的資料，沒有主題）。
    space.sessions = [
      make({'id': 's3', 'replaces': 's2', 'createdAt': 3, 'topic': '修好登录'}),
      ...space.sessions,
    ];
    space.addSession(make({'id': 's3', 'replaces': 's2', 'createdAt': 3}));
    expect([for (final session in space.sessions) session.id], ['s3', 's2', 's1']);
    expect(space.sessions.first.topic, '修好登录');
    expect(notified, 2);
    space.dispose();
  });

  test('忽略過的提示記在偏好裡；讀不懂的當成沒有', () {
    final prefs = Prefs.memory({'reconnectDismissed': 'c2'});
    expect(prefs.reconnectDismissed, isEmpty);
    prefs.reconnectDismissed = {'s1': 'c2'};
    expect(prefs.reconnectDismissed, {'s1': 'c2'});
  });

  testWidgets('電腦：內距 7 6 7 12、下面隔 8，框、圖示、「忽略」照 CSS 像素（reconnect-ready，786.2×48）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final h = Harness();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: testSans),
        builder: (context, child) => UiScale(
          touch: false,
          child: TapThemeScope(brightness: Brightness.light, child: child!),
        ),
        home: Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: const EdgeInsets.only(left: 382.9 * desktopPx, top: 641.2 * desktopPx),
            child: SizedBox(
              width: 786.2 * desktopPx,
              child: ReconnectNote(session: make(), api: h.api, dismissed: false, onDismiss: () {}, onReplaced: (_) {}),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    // reconnect-ready-desktop-light.txt：div.dock-note.is-reconnect [382.9,641.2 786.2×48]（內距 7 6 7 12，下面離輸入卡 8），
    // 圖示 [395.9,658.5 14×14]、字從 416.9，「重新连接」[1066.1,649.2 68×32]，「忽略」[1136.1,652.2 26×26]（右緣 1162.1）。
    final box = noteBox(tester);
    expect(box.left, moreOrLessEquals(382.9, epsilon: 0.05));
    expect(box.width, moreOrLessEquals(786.2, epsilon: 0.05));
    expect(box.height, moreOrLessEquals(48, epsilon: 0.5));
    expect(tester.getRect(_note).height - box.height, moreOrLessEquals(8, epsilon: 0.05));
    final icon = tester.getRect(find.descendant(of: _note, matching: find.byType(TapIconView)).first);
    expect(icon.width, moreOrLessEquals(14, epsilon: 0.01));
    expect(icon.left - box.left, moreOrLessEquals(13, epsilon: 0.05));
    expect(icon.top - box.top, moreOrLessEquals(658.5 - 641.2, epsilon: 0.6));
    final text = tester.getRect(find.descendant(of: _note, matching: find.byType(RichText)).first);
    expect(text.left - box.left, moreOrLessEquals(416.9 - 382.9, epsilon: 0.05));
    final dismiss = tester.getRect(find.bySemanticsLabel('忽略，这次不重新连接'));
    expect(dismiss.width, moreOrLessEquals(26, epsilon: 0.01));
    expect(dismiss.height, moreOrLessEquals(26, epsilon: 0.01));
    expect(box.right - dismiss.right, moreOrLessEquals(7, epsilon: 0.05));
    final reconnect = tester.getRect(find.ancestor(of: find.text('重新连接'), matching: find.byType(Container)).first);
    expect(reconnect.height, moreOrLessEquals(32, epsilon: 0.01));
    expect(dismiss.left - reconnect.right, moreOrLessEquals(2, epsilon: 0.05));
  });
}
