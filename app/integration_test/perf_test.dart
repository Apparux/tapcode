// 量畫面的流暢度：在 Mac 上用 profile 模式跑 macOS 版（iOS 模擬器不能用 profile 模式）。
// 五段：長對話上下捲動、手機的會話欄抽屜拉出推回、像素寵物推工作膠囊（帶三隻小幫手），
// 液态玻璃主題的漸層底上長對話捲動、推入的一頁（後面是毛玻璃）裡上下捲動。
// 每一段記下時間軸，test_driver/perf_driver.dart 算出每一幀的建置、繪製時間與掉幀數，寫到 build/<段落>.timeline_summary.json。
// 用固定的資料（不連後端），每次量的都一樣，改動前後比得起來。
import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/pet.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/theme_check.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/drawer.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/page_sheet.dart';
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/theme_surface.dart';
import 'package:tap_code/ui/ui_scale.dart';

/// 固定的對話紀錄。
class _Fixed extends ChangeNotifier implements TranscriptSource {
  _Fixed(List<TranscriptEvent> list) : events = EventLog.of(list), timeline = buildTimeline(list);

  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  final EventLog events;
  @override
  final Timeline timeline;
  @override
  Future<void> loadOlder() async {}
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));
  @override
  List<Subagent> get subagents => const [];
}

/// 60 輪的對話：每輪一句話、兩個步驟、一段有標題、清單、程式碼的回覆。
List<TranscriptEvent> _longConversation() {
  final events = <TranscriptEvent>[];
  var at = 1000;
  for (var round = 0; round < 60; round++) {
    events
      ..add(UserEvent(uuid: 'u$round', at: at, text: '第 $round 轮：检查 src/module$round.ts 里的问题，顺便补上测试'))
      ..add(
        ToolEvent(uuid: 'a$round', at: at + 100, id: 't$round', name: 'Bash', summary: 'npm test', description: '运行测试'),
      )
      ..add(ResultEvent(uuid: 'r$round', at: at + 900, id: 't$round', ok: true, text: '12 passed'))
      ..add(
        AssistantEvent(
          uuid: 'b$round',
          at: at + 1200,
          model: 'claude-opus-5-5',
          text:
              '## 第 $round 轮的结果\n\n- 修好了 `parse()` 的边界情况\n- 补了 **3** 个测试\n- 还有一处待确认\n\n'
              '```ts\nexport function parse(input: string): number {\n  const value = Number(input.trim());\n'
              '  if (Number.isNaN(value)) throw new Error("bad input");\n  return value;\n}\n```\n\n'
              '需要我接着处理剩下的那一处吗？',
        ),
      )
      ..add(TurnEvent(at: at + 1300, ms: 1300, cost: 0.01));
    at += 60000;
  }
  return events;
}

/// App 的外框：主題、介面大小（跟 lib/main.dart 一樣），內容放在手機大小的框裡。
Widget _app(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  home: UiScale(
    touch: true,
    child: TapThemeScope(
      brightness: Brightness.light,
      child: Builder(
        builder: (context) => ColoredBox(
          color: TapTheme.colorsOf(context).bg,
          child: Center(child: SizedBox(width: 402, height: 874, child: child)),
        ),
      ),
    ),
  ),
);

/// 液态玻璃的深色（只寫這兩段用得到的變數）：整個介面最底層是漸層（--app-bg）、會話區透明、面板半透明，後面是毛玻璃。
final _glass = ThemePack(
  id: 'liquid-glass',
  hash: 'perf',
  build: checkTheme('liquid-glass', {
    'id': 'liquid-glass',
    'name': '液态玻璃',
    'version': '1.0.0',
    'apiVersion': 1,
    'variants': {
      'dark': {
        'tokens': {
          '--bg': '#191a31',
          '--fg': '#ffffff',
          '--app-bg':
              'radial-gradient(42vmax 42vmax at 10% 14%, rgb(168 85 247 / 0.3), transparent 62%), '
              'radial-gradient(38vmax 38vmax at 92% 8%, rgb(78 205 196 / 0.18), transparent 62%), '
              'radial-gradient(46vmax 46vmax at 78% 96%, rgb(255 45 146 / 0.2), transparent 62%), '
              'linear-gradient(135deg, #1a1a2e 0%, #16213e 50%, #0f0f23 100%)',
          '--session-bg': 'transparent',
          '--panel-bg': 'rgb(26 27 50 / 0.78)',
          '--panel-backdrop': 'blur(24px) saturate(1.6)',
        },
      },
    },
  }),
);

/// 液态玻璃的外框（跟 lib/main.dart 一樣，最底層是 ThemeCanvas），內容放在手機大小的框裡。
Widget _glassApp(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  builder: (context, home) => UiScale(
    touch: true,
    child: TapThemeScope(
      pack: _glass,
      child: ThemeCanvas(child: home!),
    ),
  ),
  home: Center(child: SizedBox(width: 402, height: 874, child: child)),
);

Widget _conversation() => Conversation(
  feed: _Fixed(_longConversation()),
  agent: 'claude',
  live: false,
  onMissing: (_) {},
  reply: (text, _) => MarkdownView(text, onFile: (_) {}, onLink: (_) {}),
);

/// 不連後端的工作區：一個專案、40 個會話。
class _Workspace extends Workspace {
  _Workspace() : super(Servers(MemoryStore())) {
    space
      ..projects = [
        Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/srv/web-app'}),
      ]
      ..sessions = [
        for (var i = 0; i < 40; i++)
          Session.fromJson({
            'id': 's$i',
            'projectId': 'p1',
            'title': '第 $i 个会话：检查测试与构建',
            'agent': i.isEven ? 'claude' : 'codex',
            'status': 'running',
            'createdAt': 1794000000000 - i * 3600000,
          }),
      ];
  }

  final space = ServerSpace(const Server(id: 's1', name: '本机', address: 'http://127.0.0.1:1', token: 't'));

  @override
  List<ServerSpace> get spaces => [space];

  @override
  List<Project> get projects => space.projects;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  // 照真的畫面更新率畫每一幀（不是測試用的假時間），量到的才是使用者看到的。
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('長對話上下捲動', (tester) async {
    await tester.pumpWidget(_app(_conversation()));
    await tester.pumpAndSettle();
    final list = find.byType(ListView).first;
    await binding.traceAction(() async {
      for (var i = 0; i < 4; i++) {
        // 清單是反過來排的：往下拖是往前（更早的內容）捲。
        await tester.timedDrag(list, const Offset(0, 500), const Duration(milliseconds: 400));
        await tester.fling(list, const Offset(0, 400), 3000);
        await tester.pumpAndSettle();
        await tester.fling(list, const Offset(0, -400), 3000);
        await tester.pumpAndSettle();
      }
    }, reportKey: 'conversation_scroll');
  });

  testWidgets('會話欄抽屜拉出、推回', (tester) async {
    final workspace = _Workspace();
    var open = false;
    await tester.pumpWidget(
      _app(
        StatefulBuilder(
          builder: (context, setState) => TapDrawer(
            open: open,
            onOpen: () => setState(() => open = true),
            onClose: () => setState(() => open = false),
            panel: Sidebar(
              workspace: workspace,
              activeId: 's0',
              openIds: const {'s0'},
              onSelect: (_) {},
              onClose: () => setState(() => open = false),
              onNew: (_) {},
              onMissing: (_) {},
            ),
            child: _conversation(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TapDrawer));
    await binding.traceAction(() async {
      for (var i = 0; i < 4; i++) {
        await tester.timedDragFrom(
          origin + const Offset(4, 400),
          const Offset(260, 0),
          const Duration(milliseconds: 350),
        );
        await tester.pumpAndSettle();
        await tester.timedDragFrom(
          origin + const Offset(280, 500),
          const Offset(-240, 0),
          const Duration(milliseconds: 300),
        );
        await tester.pumpAndSettle();
      }
    }, reportKey: 'drawer_drag');
  });

  testWidgets('像素寵物推工作膠囊（三隻小幫手）', (tester) async {
    final link = LayerLink();
    final host = GlobalKey();
    final stage = PetStage();
    final draft = TextEditingController();
    await tester.pumpWidget(
      _app(
        Stack(
          children: [
            Column(
              children: [
                Expanded(
                  child: Stack(
                    children: [
                      Positioned.fill(child: _conversation()),
                      Positioned(
                        left: 16,
                        right: 16,
                        bottom: 0,
                        child: Center(
                          key: stage.barKey,
                          child: PetPill(
                            stage: stage,
                            child: Container(
                              width: 180,
                              height: 34,
                              decoration: BoxDecoration(
                                color: const Color(0xfff4f4fb),
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(6),
                  child: Stack(
                    key: host,
                    children: [
                      const SizedBox(height: 110, width: double.infinity),
                      Positioned(
                        top: 0,
                        right: 0,
                        child: CompositedTransformTarget(link: link, child: const SizedBox.shrink()),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            Positioned(
              left: 0,
              top: 0,
              child: Pet(
                link: link,
                host: host,
                agent: 'claude',
                mood: PetMood.working,
                stage: stage,
                draft: draft,
                crew: const ['a', 'b', 'c'],
              ),
            ),
          ],
        ),
      ),
    );
    await binding.traceAction(() async {
      await Future<void>.delayed(const Duration(seconds: 6));
    }, reportKey: 'pet_push');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('液态玻璃：漸層的底上長對話捲動', (tester) async {
    await tester.pumpWidget(_glassApp(_conversation()));
    await tester.pumpAndSettle();
    final list = find.byType(ListView).first;
    await binding.traceAction(() async {
      for (var i = 0; i < 4; i++) {
        await tester.timedDrag(list, const Offset(0, 500), const Duration(milliseconds: 400));
        await tester.fling(list, const Offset(0, 400), 3000);
        await tester.pumpAndSettle();
        await tester.fling(list, const Offset(0, -400), 3000);
        await tester.pumpAndSettle();
      }
    }, reportKey: 'glass_conversation_scroll');
  });

  testWidgets('液态玻璃：推入的一頁（後面是毛玻璃）裡上下捲動', (tester) async {
    await tester.pumpWidget(_glassApp(_conversation()));
    await tester.pumpAndSettle();
    unawaited(
      showPageSheet<void>(
        tester.element(find.byType(Conversation)),
        title: '外观',
        builder: (context) => ListView(
          key: const ValueKey('glass-page'),
          padding: const EdgeInsets.all(16),
          children: [
            for (var i = 0; i < 80; i++)
              Container(
                height: 56,
                margin: const EdgeInsets.only(bottom: 12),
                alignment: Alignment.centerLeft,
                padding: const EdgeInsets.symmetric(horizontal: 14),
                decoration: BoxDecoration(
                  border: Border.all(color: TapTheme.colorsOf(context).border),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text('第 $i 项', style: TapText.sans(13, color: TapTheme.colorsOf(context).fg)),
              ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final list = find.byKey(const ValueKey('glass-page'));
    await binding.traceAction(() async {
      for (var i = 0; i < 4; i++) {
        await tester.fling(list, const Offset(0, -400), 3000);
        await tester.pumpAndSettle();
        await tester.fling(list, const Offset(0, 400), 3000);
        await tester.pumpAndSettle();
      }
    }, reportKey: 'glass_page_scroll');
  });
}
