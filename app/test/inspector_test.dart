// 右側欄（pages/session/inspector.dart）與「改动」（changes_panel.dart）：手機那一頁的截圖（跟網頁端 measure.mjs 的 inspector
// 情境同一份資料：main 分支、src/login.ts 改了 +2 −1、src/token.ts 是新檔），範圍、diff、撤銷這段、提交送出的請求。
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/semantics.dart' show SemanticsAction, SemanticsFlag;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/cli/session.dart' show OptionOverride;
import 'package:tap_code/logic/inspector.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/commit_box.dart' show GitErrorView, OperationBanner;
import 'package:tap_code/pages/session/details_panel.dart' show DetailsPanel;
import 'package:tap_code/pages/session/diff_notes.dart';
import 'package:tap_code/pages/session/files_panel.dart' show FilePreview, imageFailedText;
import 'package:tap_code/pages/session/git_menus.dart' show GitMenuItem;
import 'package:tap_code/pages/session/inspector.dart';
import 'package:tap_code/pages/session/key_bar.dart' show KeyBar;
import 'package:tap_code/pages/session/shells_panel.dart' show ShellsPanel;
import 'package:tap_code/pages/session/terminal_view.dart' show TerminalStage;
import 'package:tap_code/platform/open_url.dart';
import 'package:tap_code/state/git_feed.dart';
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart' show Server;
import 'package:tap_code/state/workspace.dart' show ServerSpace;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/code_editor.dart';
import 'package:tap_code/ui/controls.dart' show TapButton, TapTextButton;
import 'package:tap_code/ui/drop_menu.dart' show LevelHead;
import 'package:tap_code/ui/icon.dart' show MascotView, TapIcon, TapIconView;
import 'package:tap_code/ui/pet.dart' show Pet;
import 'package:tap_code/ui/ui_scale.dart';
import 'package:tap_code/ui/view_prefs.dart';

import 'composer_test.dart' show phone;
import 'conversation_test.dart' show Fixed;
import 'flutter_test_config.dart';
import 'golden_tones.dart';
import 'press_test.dart' show fillOf, pressOn;

/// 假的後端：照路徑回答，記下送出的請求與內容。
class _Api extends Api {
  _Api() : super('http://fake');

  final requests = <(String, String, Object?)>[];

  /// 「PR 与 CI」（GET git/pr）回什麼；沒給是 gh 用不了。
  Object? pull;

  /// 「对比分支」（GET git/compare）回什麼；沒給是沒有可比的分支（null）。
  Object? compare;

  /// 获取（POST git/fetch）失敗的原因；沒給時照常做完。
  ApiError? fetchError;

  /// 新建分支（POST git/branches）失敗的原因；沒給時照常做完。
  ApiError? branchError;

  Object? reply(String method, String path, [Object? body]) {
    if (path.contains('/usage?')) return sessionUsage;
    if (path.endsWith('/git/pr') && method == 'GET') return pull ?? {'available': false, 'reason': '没有安装 gh'};
    if (path.endsWith('/git/pr')) return {'status': status(), 'message': '已建立 PR #13'};
    if (path.endsWith('/preview') && body is Map && body['path'] == 'notes.md') {
      return {
        'kind': 'text',
        'url': '/api/v1/preview/p1/notes.md',
        'size': utf8.encode(notesMarkdown).length,
        'name': 'notes.md',
        'mime': 'text/markdown',
      };
    }
    if (path.endsWith('/preview') && body is Map && body['path'] == 'broken.png') {
      return {
        'kind': 'image',
        'url': '/api/v1/preview/p1/broken.png',
        'size': 12,
        'name': 'broken.png',
        'mime': 'image/png',
      };
    }
    if (path.endsWith('/preview')) {
      return {
        'kind': 'text',
        'url': '/api/v1/preview/p1/login.ts',
        'size': 120,
        'name': 'login.ts',
        'mime': 'text/plain',
      };
    }
    if (path.contains('/file?path=')) {
      return {'path': 'src/login.ts', 'content': 'export function login() {}\n', 'etag': 'e1', 'readonly': false};
    }
    if (method == 'PUT' && path.endsWith('/file')) return {'etag': 'e2'};
    if (path.endsWith('/settings')) {
      return {
        'files': <Object>[],
        'granted': ['Bash(npm test:*)'],
      };
    }
    if (path.endsWith('/git/branches')) {
      return {
        'current': 'main',
        'local': [
          {
            'name': 'main',
            'current': true,
            'hash': 'a09cf76aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            'upstream': 'origin/main',
            'ahead': 1,
            'behind': 0,
            'gone': false,
            'at': 1000,
            'subject': 'init',
          },
          {
            'name': 'feature',
            'current': false,
            'hash': 'b1',
            'ahead': 0,
            'behind': 0,
            'gone': false,
            'at': 900,
            'subject': '加上搜索',
          },
        ],
        'remote': [
          {'name': 'origin/main', 'remote': 'origin', 'branch': 'main', 'hash': 'c1', 'at': 800, 'subject': 'init'},
        ],
        'remotes': ['origin'],
      };
    }
    if (path.contains('/git/push-preview')) {
      return {
        'branch': 'main',
        'remote': 'origin',
        'target': 'origin/main',
        'new': false,
        'commits': [
          {
            'hash': 'd4e5f60aaaaaaaa',
            'parents': <String>[],
            'author': 'preview',
            'at': 1000,
            'refs': [],
            'subject': '修好登录',
          },
        ],
        'more': false,
        'remotes': ['origin'],
      };
    }
    if (path.endsWith('/git/stash')) return <Object>[];
    if (path.endsWith('/git/pull')) {
      return body is Map && body['mode'] != null
          ? {'status': status(), 'message': '已合并 origin/main'}
          : {
              'status': status(),
              'message': '',
              'choice': {'upstream': 'origin/main', 'ahead': 1, 'behind': 2},
            };
    }
    if (path.endsWith('/git/merge')) return {'status': status(), 'message': '已合并 feature'};
    if (path.endsWith('/git/push')) return {'status': status(), 'message': '已推送到 origin/main'};
    if (path.endsWith('/git/branches') && method == 'POST') return {'status': status(), 'message': '已创建分支'};
    if (path.endsWith('/git/compare')) return compare;
    if (path.contains('/git/diff?path=src%2Flogin.ts')) return {'text': loginDiff, 'truncated': false};
    if (path.endsWith('/git/commit')) return {'status': status(files: []), 'message': '已提交 2 个文件'};
    if (path.endsWith('/git/revert-hunk')) return {'status': status(), 'message': '已撤销'};
    if (path.contains('/files?session=')) {
      return {
        'repo': true,
        'files': ['README.md', 'src/login.ts', 'src/token.ts'],
        'truncated': false,
      };
    }
    if (path.contains('/git/log?')) {
      return {
        'commits': [
          {
            'hash': 'a09cf76aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
            'parents': <String>[],
            'author': 'preview',
            'email': 'preview@example.com',
            'at': 1000,
            'refs': [
              {'name': 'main', 'kind': 'local', 'current': true},
            ],
            'subject': 'init',
          },
        ],
        'more': false,
      };
    }
    if (path.contains('/git/commits/')) {
      return {
        'hash': commitHash,
        'parents': <String>[],
        'author': 'preview',
        'email': 'preview@example.com',
        'committer': 'preview',
        'at': DateTime(2026, 11, 14, 3, 6).millisecondsSinceEpoch ~/ 1000,
        'subject': 'init',
        'body': '',
        'refs': [
          {'name': 'main', 'kind': 'local', 'current': true},
        ],
        'files': [
          {'path': 'README.md', 'kind': 'added', 'added': 3, 'removed': 0},
          {'path': 'src/login.ts', 'kind': 'added', 'added': 3, 'removed': 0},
        ],
        'truncated': false,
      };
    }
    if (path.endsWith('/shells')) return <Object>[];
    return const {'ok': true};
  }

  Future<T> _call<T>(String method, String path, [Object? body]) async {
    requests.add((method, path, body));
    if (path.endsWith('/git/fetch') && fetchError != null) throw fetchError!;
    if (path.endsWith('/git/branches') && method == 'POST' && branchError != null) throw branchError!;
    return jsonDecode(jsonEncode(reply(method, path, body))) as T;
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) => _call<T>('POST', path, body);

  @override
  Future<T> put<T>(String path, [Object? body]) => _call<T>('PUT', path, body);
}

class _Space extends ServerSpace {
  _Space(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final _Api fake;

  @override
  Api get api => fake;
}

/// 提交詳情看的那一個提交（跟網頁端量的 inspector-commit 同一個樣子：init，兩個新檔）。
const commitHash = 'd8729050f180c0fe7490a721670b8f2954b9f2bc';

/// 右側欄「文件」預覽的 Markdown（跟 app/tool/preview/editor-samples.mjs 的 notes.md 同一份：233 B、14 行）。
const notesMarkdown = '''# 部署说明

本文件说明 **测试环境** 的部署步骤。

## 准备

1. 安装 `node` 与 `cargo`
2. 运行 `npm run build`

```bash
scripts/limit.sh -- npm run build
```

- 链接：[文档](https://example.invalid/docs)
''';

const loginDiff = '''diff --git a/src/login.ts b/src/login.ts
--- a/src/login.ts
+++ b/src/login.ts
@@ -1,3 +1,4 @@
-export function login(name: string) {
+export function login(name: string, password: string) {
+  if (!password) throw new Error("需要密码");
   return name.trim();
 }
''';

Map<String, Object?> status({List<Map<String, Object?>>? files}) => {
  'repo': true,
  'branch': 'main',
  'ahead': 0,
  'behind': 0,
  'head': 'a09cf76aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  'files':
      files ??
      [
        {'path': 'src/login.ts', 'kind': 'modified', 'added': 2, 'removed': 1},
        {'path': 'src/token.ts', 'kind': 'untracked', 'added': 1, 'removed': 0},
      ],
};

final session = Session.fromJson({
  'id': 's1',
  'projectId': 'p1',
  'title': '跑一下测试，看看哪里有问题',
  'topic': '跑一下测试，看看哪里有问题',
  'agent': 'claude',
  'createdAt': DateTime(2026, 11, 12, 9).millisecondsSinceEpoch,
  'status': 'running',
  'cli': {'state': 'idle', 'since': 1},
});

/// 會話用量（GET /sessions/s1/usage）：一個模型、花費依類別拆開。
const sessionUsage = {
  'generatedAt': 1,
  'total': {'input': 1540, 'output': 340, 'cacheRead': 0, 'cacheWrite': 0, 'costUsd': 0.0812},
  'byModel': [
    {
      'agent': 'claude',
      'model': 'claude-opus-5-5',
      'input': 1540,
      'output': 340,
      'cacheRead': 0,
      'cacheWrite': 0,
      'messages': 2,
      'costUsd': 0.0812,
      'costs': {'input': 0.0666, 'output': 0.0146, 'cacheRead': 0, 'cacheWrite': 0},
    },
  ],
  'conversations': <Object>[],
};

/// 交付卡的那一輪（跟網頁端量的 share-round 同一份：改 login.ts、跑 npm test 通過、用時 1m 23s）。
final resultEvents = [
  UserEvent(uuid: 'u1', at: 1000, text: '修好登录的测试，再截图看看页面'),
  ToolEvent(uuid: 'a0', at: 1500, id: 'r0', name: 'Read', summary: 'src/login.ts'),
  ResultEvent(uuid: 'b0', at: 1600, id: 'r0', ok: true),
  ToolEvent(uuid: 'a1', at: 2000, id: 'e1', name: 'Edit', summary: 'src/login.ts'),
  ResultEvent(uuid: 'r1', at: 3000, id: 'e1', ok: true, added: 2, removed: 1),
  ToolEvent(uuid: 'a2', at: 4000, id: 't1', name: 'Bash', summary: 'npm test', description: '运行测试'),
  ResultEvent(uuid: 'r2', at: 6000, id: 't1', ok: true, text: '13 passed'),
  TurnEvent(at: 84400, ms: 83400, cost: 0.07),
];

final events = [
  UserEvent(uuid: 'u1', at: 1000, text: '跑一下测试，看看哪里有问题'),
  ToolEvent(uuid: 'a1', at: 1200, id: 't1', name: 'Bash', summary: 'npm test', description: '运行测试'),
  ResultEvent(uuid: 'r1', at: 2600, id: 't1', ok: true, text: '12 passed, 1 failed'),
  TurnEvent(at: 3100, ms: 2100, cost: 0.0088),
];

/// 頁面包上主題；git 操作的提示畫在 Navigator 的 Overlay，主題要包在它外面。
Widget wrap(Widget page, Brightness brightness) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => TapThemeScope(brightness: brightness, child: child!),
  home: DefaultTextStyle.merge(
    style: const TextStyle(fontFamily: testSans),
    child: page,
  ),
);

/// 電腦：滑鼠操作（整個畫面放大 14/13），1280×860。
Widget desktopWrap(Widget page, Brightness brightness) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => UiScale(
    touch: false,
    child: TapThemeScope(brightness: brightness, child: child!),
  ),
  home: DefaultTextStyle.merge(
    style: const TextStyle(fontFamily: testSans),
    child: page,
  ),
);

class _Harness {
  _Harness([this.list]) {
    git = GitFeed(space, 's1')..settle(status().cast<String, dynamic>());
  }

  final api = _Api();
  late final space = _Space(api);
  late final GitFeed git;
  final List<TranscriptEvent>? list;
  final view = ValueNotifier(defaultView.patch(tab: InspectorTab.changes));
  final prefs = Prefs.memory();
  final missing = <String>[];

  /// 「只引用行号」放進輸入卡的字、「放进输入卡」的那段話。
  final references = <String>[];
  final sent = <String>[];
  ValueChanged<String>? onManage;
  ValueChanged<String>? onJump;

  /// 輸入卡上剛改、CLI 還沒回報的設定（「详情」的模型、思考强度、审批模式）。
  OptionOverride overrides = const OptionOverride();

  /// 看的會話（預設是上面那一個；「恢复命令」要對上 CLI 的對話 ID）。
  Session subject = session;

  Widget build() => Builder(
    builder: (context) => DefaultTextStyle.merge(
      // 整頁的字照 CSS 的 half-leading 排（推入的那一頁也是）。
      style: const TextStyle(leadingDistribution: TextLeadingDistribution.even),
      child: ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Inspector(
          data: InspectorData(
            space: space,
            session: subject,
            onMissing: missing.add,
            feed: Fixed(list ?? events),
            available: true,
            git: git,
            prefs: prefs,
            onReference: references.add,
            onManage: onManage,
            onJump: onJump,
            overrides: overrides,
            onComments: (text) {
              sent.add(text);
              return true;
            },
          ),
          view: view,
          sheet: true,
          onClose: () {},
        ),
      ),
    ),
  );

  /// 電腦：會話區（1008 寬）右邊固定的一張卡片，1280×860 的視窗裡靠右擺（跟上面「電腦的右側欄」那幾項一樣）。
  Widget desktop(Brightness brightness) => desktopWrap(
    Builder(
      builder: (context) => ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: Align(
          alignment: Alignment.centerRight,
          child: InspectorPanel(
            data: InspectorData(
              space: space,
              session: subject,
              onMissing: missing.add,
              feed: Fixed(list ?? events),
              available: true,
              git: git,
              prefs: prefs,
              onReference: references.add,
              onManage: onManage,
              onJump: onJump,
              overrides: overrides,
            ),
            view: view,
            room: 1008,
            floating: false,
            onClose: () {},
          ),
        ),
      ),
    ),
    brightness,
  );

  void dispose() => git.dispose();
}

/// 電腦的視窗：1280×860、一倍像素。
void desktopView(WidgetTester tester) {
  tester.view.physicalSize = const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(clearInspectorViews);

  for (final brightness in Brightness.values) {
    testWidgets('手機的右側欄：改动（未提交）與看 diff（${brightness.name}）', (tester) async {
      await phone(tester);
      final h = _Harness();
      await tester.pumpWidget(wrap(h.build(), brightness));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('main'), findsOneWidget);
      expect(find.text('2 个文件'), findsOneWidget);
      expect(find.bySemanticsLabel('改动 2'), findsOneWidget);
      // 沒有可以對比的分支：上一轮、未提交、这段对话。
      expect(find.bySemanticsLabel('上一轮'), findsOneWidget);
      expect(find.bySemanticsLabel('对比分支'), findsNothing);
      // 「交叉审查」（`.changes-review`）：左右內距 6、圖示 14、與字隔 4，緊接著右邊隔 2 是「重新读取」（網頁端 inspector 情境
      // TAB=改动：[288,98 78×36]，圖示 294、字 312，重新读取 368）。
      final review = tester.getRect(find.bySemanticsLabel('交叉审查'));
      final reviewIcon = tester.getRect(
        find.descendant(of: find.bySemanticsLabel('交叉审查'), matching: find.byType(TapIconView)),
      );
      final reviewText = tester.getRect(find.text('交叉审查'));
      expect(reviewIcon.left - review.left, moreOrLessEquals(6, epsilon: 0.01));
      expect(reviewIcon.width, moreOrLessEquals(14, epsilon: 0.01));
      expect(reviewText.left - reviewIcon.right, moreOrLessEquals(4, epsilon: 0.01));
      expect(review.right - reviewText.right, moreOrLessEquals(6, epsilon: 0.01));
      expect(tester.getRect(find.bySemanticsLabel('重新读取')).left - review.right, moreOrLessEquals(2, epsilon: 0.01));
      await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/inspector_changes_${brightness.name}.png'));
      await tester.tap(find.text('login.ts'));
      await tester.pump(const Duration(milliseconds: 100));
      // diff 讀回來之後再畫一次。
      await tester.pump();
      expect(h.view.value.diff, 'src/login.ts');
      expect(find.text('第 1 行起'), findsOneWidget);
      expect(find.bySemanticsLabel('返回改动'), findsOneWidget);
      // 「撤销这段」（`.diff-hunk-bar .text-button`）：左右內距 6、圖示 13，靠著那一列的右邊（內距 4）。
      final revert = tester.getRect(find.bySemanticsLabel('撤销这段'));
      final revertIcon = tester.getRect(
        find.descendant(of: find.bySemanticsLabel('撤销这段'), matching: find.byType(TapIconView)),
      );
      expect(revertIcon.left - revert.left, moreOrLessEquals(6, epsilon: 0.01));
      expect(revertIcon.width, moreOrLessEquals(13, epsilon: 0.01));
      expect(revert.right - tester.getRect(find.text('撤销这段')).right, moreOrLessEquals(6, epsilon: 0.01));
      await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/inspector_diff_${brightness.name}.png'));
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });
  }

  for (final brightness in lightOnly) {
    testWidgets('手機的右側欄：交付卡（${brightness.name}）', (tester) async {
      await phone(tester);
      final h = _Harness(resultEvents);
      h.view.value = h.view.value.patch(tab: InspectorTab.result);
      await tester.pumpWidget(wrap(h.build(), brightness));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('任务：修好登录的测试，再截图看看页面'), findsOneWidget);
      expect(find.text('通过'), findsOneWidget);
      expect(find.text('1m 23s'), findsOneWidget);
      await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/inspector_result_${brightness.name}.png'));
      // 「查看 Diff」：換到改动、看那一輪。
      await tester.tap(find.text('查看 Diff'));
      await tester.pump();
      expect(h.view.value.tab, InspectorTab.changes);
      expect(h.view.value.scope, const ChangeScope.turn('u-u1'));
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });
  }

  for (final (tab, name) in [
    (InspectorTab.details, 'details'),
    (InspectorTab.files, 'files'),
    (InspectorTab.git, 'git'),
    (InspectorTab.terminal, 'terminal'),
  ]) {
    testWidgets('手機的右側欄：$name（light）', (tester) async {
      await phone(tester);
      final h = _Harness(resultEvents);
      h.view.value = h.view.value.patch(tab: tab);
      // 「运行时长」「开始于」照現在的時刻寫：固定成會話開始後一小時。
      await withClock(Clock.fixed(DateTime(2026, 11, 12, 10)), () async {
        await tester.pumpWidget(wrap(h.build(), Brightness.light));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump();
        // 「详情」的用量：事件連線的推送沒到時 2 秒後用一般請求讀。
        if (tab == InspectorTab.details) {
          await tester.pump(const Duration(seconds: 3));
          await tester.pump();
        }
      });
      await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/inspector_${name}_light.png'));
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });
  }

  for (final brightness in Brightness.values) {
    testWidgets('電腦的右側欄：固定在右邊的一張卡片（改动，${brightness.name}）', (tester) async {
      desktopView(tester);
      final h = _Harness();
      await tester.pumpWidget(h.desktop(brightness));
      // 打開時卡片滑進來、淡入（200 毫秒），等它到位。
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      // 預設寬 320，加上四周 8 的空隙（照網頁端的 CSS 像素，放大 14/13 前）。
      expect(tester.getSize(find.byType(InspectorPanel)).width, closeTo(336 * desktopPx, 0.01));
      // 欄窄（380 以下）時「交叉审查」只留圖示：26×28（左右 6、圖示 14，網頁端 [1209,143 26×28]），名稱照舊是「交叉审查」。
      final review = tester.getRect(find.bySemanticsLabel('交叉审查'));
      expect(review.width, moreOrLessEquals(26, epsilon: 0.01));
      expect(review.height, moreOrLessEquals(28, epsilon: 0.01));
      expect(find.text('交叉审查'), findsNothing);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/inspector_desktop_${brightness.name}.png'),
      );
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });
  }

  for (final brightness in Brightness.values) {
    testWidgets('终端：「新建终端」緊接在膠囊後面，膠囊、關閉鍵照網頁端的大小，終端只有一層框（${brightness.name}）', (tester) async {
      // 鍵帽列上的像素寵物照固定的亂數走：截圖每次一樣。
      Pet.debugRandom = () => math.Random(1);
      addTearDown(() => Pet.debugRandom = null);
      Session shell(String id, String title) => Session.fromJson({
        'id': id,
        'projectId': 'p1',
        'title': title,
        'agent': 'shell',
        'createdAt': 1,
        'status': 'running',
        'parent': 's1',
      });
      Rect inShells(String label) =>
          tester.getRect(find.descendant(of: find.byType(ShellsPanel), matching: find.bySemanticsLabel(label)).first);
      // 手機那一頁（網頁端 402 寬：膠囊從 12、67 起，31.6 高，關閉鍵 28 見方、右邊留 3；「新建终端」31.6 見方，離膠囊 1＋4；
      // 終端卡片從 7、105.6 起，字從 16、112.6 起）。
      await phone(tester);
      final h = _Harness();
      h.view.value = h.view.value.patch(tab: InspectorTab.terminal);
      h.space.putShell(shell('sh1', '终端 1'));
      await tester.pumpWidget(wrap(h.build(), brightness));
      await tester.pump(const Duration(milliseconds: 100));
      var panel = tester.getRect(find.byType(ShellsPanel));
      var name = inShells('终端 1');
      var close = inShells('关闭终端 1');
      var add = inShells('新建终端');
      var card = tester.getRect(find.byType(TerminalStage));
      var content = tester.getRect(find.bySemanticsLabel('原生 CLI 会话输出'));
      expect(name.left - panel.left, moreOrLessEquals(11, epsilon: 0.5));
      expect(name.top - panel.top, moreOrLessEquals(9, epsilon: 0.5));
      expect(name.height, moreOrLessEquals(34 * 13 / 14, epsilon: 0.1));
      expect(close.size, Size(28, 28));
      expect(add.left - close.right, moreOrLessEquals(3 + 1 + 4, epsilon: 0.5));
      expect(add.size.width, moreOrLessEquals(34 * 13 / 14, epsilon: 0.1));
      expect(add.center.dy, moreOrLessEquals(name.center.dy, epsilon: 0.5));
      expect(card.left - panel.left, moreOrLessEquals(6, epsilon: 0.5));
      expect(card.top - panel.top, moreOrLessEquals(105.6 - 58, epsilon: 0.5));
      expect(content.left - card.left, moreOrLessEquals(9, epsilon: 0.5));
      expect(content.top - card.top, moreOrLessEquals(7, epsilon: 0.5));
      await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/inspector_shell_${brightness.name}.png'));
      await tester.pumpWidget(const SizedBox());
      // 終端的串流連不上：等它 10 秒的逾時走完。
      await tester.pump(const Duration(seconds: 11));
      h.dispose();

      // 電腦（畫面上的位置就是網頁端的 CSS 像素：膠囊 28 高、關閉鍵 22 見方，「新建终端」26 見方；卡片從 8、44 起，字再往內 9、7）。
      desktopView(tester);
      final d = _Harness();
      d.view.value = d.view.value.patch(tab: InspectorTab.terminal);
      d.space.putShell(shell('sh1', '终端 1'));
      d.space.putShell(shell('sh2', '终端 2'));
      await tester.pumpWidget(d.desktop(brightness));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      panel = tester.getRect(find.byType(ShellsPanel));
      name = inShells('终端 1');
      close = inShells('关闭终端 2');
      add = inShells('新建终端');
      card = tester.getRect(find.byType(TerminalStage));
      content = tester.getRect(find.bySemanticsLabel('原生 CLI 会话输出'));
      expect(name.left - panel.left, moreOrLessEquals(9, epsilon: 0.5));
      expect(name.top - panel.top, moreOrLessEquals(9, epsilon: 0.5));
      expect(name.height, moreOrLessEquals(28, epsilon: 0.1));
      expect(close.width, moreOrLessEquals(22, epsilon: 0.1));
      expect(inShells('终端 2').left - inShells('关闭终端 1').right, moreOrLessEquals(3 + 2, epsilon: 0.5));
      expect(add.left - close.right, moreOrLessEquals(3 + 1 + 4, epsilon: 0.5));
      expect(add.width, moreOrLessEquals(26, epsilon: 0.1));
      expect(card.left - panel.left, moreOrLessEquals(8, epsilon: 0.5));
      expect(card.top - panel.top, moreOrLessEquals(44, epsilon: 0.5));
      expect(content.left - card.left, moreOrLessEquals(9, epsilon: 0.5));
      expect(content.top - card.top, moreOrLessEquals(7, epsilon: 0.5));
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/inspector_shell_desktop_${brightness.name}.png'),
      );
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
      d.dispose();
    });
  }

  testWidgets('终端：結束了的終端，卡片下面一列「已结束（退出码 N）」與「重新打开」，膠囊前面一個空心圓', (tester) async {
    await phone(tester);
    final h = _Harness();
    h.view.value = h.view.value.patch(tab: InspectorTab.terminal);
    h.space.putShell(
      Session.fromJson({
        'id': 'sh1',
        'projectId': 'p1',
        'title': '终端 1',
        'agent': 'shell',
        'createdAt': 1,
        'status': 'exited',
        'exitCode': 2,
        'parent': 's1',
      }),
    );
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('已结束（退出码 2）'), findsOneWidget);
    expect(find.bySemanticsLabel('终端 1（已结束）'), findsOneWidget);
    final note = tester.getRect(find.text('已结束（退出码 2）'));
    expect(note.top, greaterThan(tester.getRect(find.byType(TerminalStage)).bottom));
    await tester.tap(find.bySemanticsLabel('重新打开'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(h.api.requests.where((r) => r.$1 == 'POST' && r.$2.endsWith('/shells')).single.$3, {'reopen': 'sh1'});
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 11));
    h.dispose();
  });

  testWidgets('電腦的右側欄：详情的用量與上下文，上下的間距照網頁端（1280×860 量的）', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // 「运行时长」「开始于」照現在的時刻寫：固定成會話開始後一小時，避免截圖隨執行時間變動。
    await withClock(Clock.fixed(DateTime(2026, 11, 12, 10)), () async {
      final h = _Harness();
      h.view.value = h.view.value.patch(tab: InspectorTab.details);
      await tester.pumpWidget(
        desktopWrap(
          Builder(
            builder: (context) => ColoredBox(
              color: TapTheme.colorsOf(context).bg,
              child: Align(
                alignment: Alignment.centerRight,
                child: InspectorPanel(
                  data: InspectorData(
                    space: h.space,
                    session: session,
                    onMissing: h.missing.add,
                    feed: Fixed(events),
                    available: true,
                    git: h.git,
                    prefs: h.prefs,
                  ),
                  view: h.view,
                  room: 1008,
                  floating: false,
                  onClose: () {},
                ),
              ),
            ),
          ),
          Brightness.light,
        ),
      );
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
      double top(String text) => tester.getRect(find.text(text).first).top;
      final label = top('估算花费');
      // 詳情結構：「会话信息」置頂，「用量与上下文」緊隨其後，不重複列出改动／进度／这一轮读过／产出的文件。
      expect(top('用量与上下文'), greaterThan(top('会话信息')));
      expect(find.text('打开改动'), findsNothing);
      expect(find.text('这一轮读过'), findsNothing);
      expect(find.text('产出的文件'), findsNothing);
      // Bento 排法：上面兩張 KPI 卡（估算花费、总 token）並排，接著元資訊膠囊、構成卡，再下面是「按模型」卡。
      expect(top('总 token'), moreOrLessEquals(label, epsilon: 0.5));
      expect(top('构成'), greaterThan(label));
      expect(top('按模型'), greaterThan(top('构成')));
      expect(label - top('用量与上下文'), greaterThan(0));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/inspector_details_desktop_light.png'));
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });
  });

  testWidgets('範圍：點「这段对话」換範圍；「已看」記在這台裝置', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.bySemanticsLabel('这段对话'));
    await tester.pump();
    expect(h.view.value.scope, ChangeScope.chat);
    expect(find.text('这段对话还没有编辑文件。'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('未提交'));
    await tester.pump();
    expect(h.view.value.scope, ChangeScope.git);
    // 看 diff 時勾「已看」：記在偏好裡（範圍 + 路徑 → 當時的增刪行數）。
    await tester.tap(find.text('login.ts'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.bySemanticsLabel('已看'));
    await tester.pump();
    expect(h.prefs.reviewed['s1']?.files, {'git\nsrc/login.ts': 'modified:2:1'});
    await tester.tap(find.bySemanticsLabel('返回改动'));
    await tester.pump();
    expect(h.view.value.diff, isNull);
    expect(find.text('已看 1'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  // 網頁端 inspector 情境（SCOPE=这段对话、上一轮，inspector-scope-*-light.txt）：摘要列 `p.changes-summary` 只有字時是一行字
  // 的高加下面 8（手機 24.7、電腦 26），「1 个文件」到清單第一列的檔名：手機 131.7 − 102 = 29.7，電腦 174 − 143 = 31；「未提交」
  // 前面有全選的勾，撐成 28 加 8。以前一律 28，上一轮、这段对话的清單往下 11.3（電腦 10）。
  group('改动的摘要列：只有字時照字高，「未提交」有勾時 36', () {
    double gap(WidgetTester tester, String summary) =>
        tester.getRect(find.text('login.ts')).top - tester.getRect(find.text(summary)).top;

    for (final scope in [ChangeScope.chat, ChangeScope.last]) {
      testWidgets('手機：${scope.kind.name}', (tester) async {
        await phone(tester);
        final h = _Harness(resultEvents);
        h.view.value = h.view.value.patch(scope: scope);
        await tester.pumpWidget(wrap(h.build(), Brightness.light));
        await tester.pump(const Duration(milliseconds: 100));
        expect(gap(tester, '1 个文件'), moreOrLessEquals(29.7, epsilon: 0.6));
        await tester.pumpWidget(const SizedBox());
        h.dispose();
      });

      testWidgets('電腦：${scope.kind.name}', (tester) async {
        desktopView(tester);
        final h = _Harness(resultEvents);
        h.view.value = h.view.value.patch(scope: scope);
        await tester.pumpWidget(h.desktop(Brightness.light));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();
        expect(gap(tester, '1 个文件'), moreOrLessEquals(31, epsilon: 0.6));
        await tester.pumpWidget(const SizedBox());
        h.dispose();
      });
    }

    // 網頁端 inspector 情境（未提交）：摘要列 [102 401×36]，字的中間 116，清單第一列的檔名 144.9（電腦 [143 318×36]、157、184）。
    testWidgets('手機：未提交（全選的勾 28，加下面 8）', (tester) async {
      await phone(tester);
      final h = _Harness();
      await tester.pumpWidget(wrap(h.build(), Brightness.light));
      await tester.pump(const Duration(milliseconds: 100));
      final summary = tester.getRect(find.text('2 个文件'));
      expect(tester.getRect(find.text('login.ts')).top - summary.center.dy, moreOrLessEquals(144.9 - 116, epsilon: 1));
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });

    testWidgets('電腦：未提交', (tester) async {
      desktopView(tester);
      final h = _Harness();
      await tester.pumpWidget(h.desktop(Brightness.light));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      final summary = tester.getRect(find.text('2 个文件'));
      expect(tester.getRect(find.text('login.ts')).top - summary.center.dy, moreOrLessEquals(184 - 157, epsilon: 1));
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });

    // 網頁端（測試專案開 feature 分支，SCOPE=对比分支）：摘要列
    // 手機 [102 401×36]、字的中間 116、交叉审查 [98 78×36]、清單第一列的檔名 143；電腦 [143 318×28]、153、[139 26×28]、176。
    // 沒有勾，照右邊的按鈕撐高（手機 28、電腦 20，按鈕上下各伸出 4）。
    for (final touch in [true, false]) {
      testWidgets('${touch ? '手機' : '電腦'}：对比分支（按鈕上下伸出 4）', (tester) async {
        final h = _Harness();
        h.api.compare = {
          'base': 'main',
          'commits': 1,
          'files': [
            {'path': 'src/login.ts', 'kind': 'modified', 'added': 2, 'removed': 1},
            {'path': 'src/token.ts', 'kind': 'added', 'added': 1, 'removed': 0},
          ],
          'truncated': false,
        };
        h.view.value = h.view.value.patch(scope: ChangeScope.branch);
        if (touch) {
          await phone(tester);
          await tester.pumpWidget(wrap(h.build(), Brightness.light));
          await tester.pump(const Duration(milliseconds: 100));
        } else {
          desktopView(tester);
          await tester.pumpWidget(h.desktop(Brightness.light));
          await tester.pump(const Duration(milliseconds: 250));
        }
        await tester.pump();
        final summary = tester.getRect(find.text('1 个提交'));
        final review = tester.getRect(find.bySemanticsLabel('交叉审查'));
        expect(
          tester.getRect(find.text('login.ts')).top - summary.center.dy,
          moreOrLessEquals(touch ? 143 - 116 : 176 - 153, epsilon: 1),
        );
        expect(review.height, moreOrLessEquals(touch ? 36 : 28, epsilon: 0.01));
        expect(review.center.dy, moreOrLessEquals(summary.center.dy, epsilon: 0.6));
        await tester.pumpWidget(const SizedBox());
        h.dispose();
      });
    }

    // 網頁端（同一個測試專案，feature 合併 main 時 README.md 衝突，SCOPE=未提交，inspector-scope-merge-*-light.txt）：範圍那一排下面
    // 接著衝突的橫幅 div.git-banner（下外距 6），摘要列上面照樣留 8：手機橫幅的底 200.8、摘要列 [206.8 401×44]、字的中間 228.85；
    // 電腦 260.5、[266.5 318×36]、284.5。以前 App 上面不留，字高了 8。
    for (final touch in [true, false]) {
      testWidgets('${touch ? '手機' : '電腦'}：合併到一半，摘要列接在衝突的橫幅下面', (tester) async {
        final h = _Harness();
        h.git.settle(<String, dynamic>{
          ...status(
            files: [
              {'path': 'README.md', 'kind': 'conflicted', 'added': 0, 'removed': 0},
            ],
          ),
          'branch': 'feature',
          'operation': {'kind': 'merge', 'subject': 'main'},
        });
        if (touch) {
          await phone(tester);
          await tester.pumpWidget(wrap(h.build(), Brightness.light));
          await tester.pump(const Duration(milliseconds: 100));
        } else {
          desktopView(tester);
          await tester.pumpWidget(h.desktop(Brightness.light));
          await tester.pump(const Duration(milliseconds: 250));
        }
        await tester.pump();
        // OperationBanner 的框連外距（下 6）一起量。
        final banner = tester.getRect(find.byType(OperationBanner));
        final summary = tester.getRect(find.text('1 个文件'));
        expect(
          summary.center.dy - banner.bottom,
          moreOrLessEquals(touch ? 228.85 - 200.8 - 6 : 284.5 - 260.5 - 6, epsilon: 0.6),
        );
        await tester.pumpWidget(const SizedBox());
        h.dispose();
      });
    }

    // 網頁端（CommitBox.tsx 橫幅量測值；手機 390×844 觸控、電腦 1280×860）：「中止…」
    // （`.text-button.git-banner-abort`）是說明灰的字，`margin-left: -8px` 讓字跟上面的圖示對齊（都在橫幅左緣往右 12，按鈕
    // 本身在 4）；字級是文字按鈕預設的 13×縮放（手機 12.0714、電腦 13）。按住時灰底、--fg-2 的字（淺色 oklch(0.965 …)、
    // oklch(0.38 0.014 285.82)，深色 oklch(0.24 …)、oklch(0.82 0.008 285.82)），不是共用的品牌色薄染。以前 App 是品牌色
    // 的字、12.5×縮放、比圖示右 8。
    for (final touch in [true, false]) {
      for (final brightness in Brightness.values) {
        testWidgets('「中止…」灰字、跟圖示對齊；按著時灰底、--fg-2 的字（${touch ? '手機' : '電腦'}，${brightness.name}）', (tester) async {
          final c = brightness == Brightness.light ? TapColors.light : TapColors.dark;
          final h = _Harness();
          h.git.settle(<String, dynamic>{
            ...status(
              files: [
                {'path': 'README.md', 'kind': 'conflicted', 'added': 0, 'removed': 0},
              ],
            ),
            'branch': 'feature',
            'operation': {'kind': 'merge', 'subject': 'main'},
          });
          if (touch) {
            await phone(tester);
            await tester.pumpWidget(wrap(h.build(), brightness));
            await tester.pump(const Duration(milliseconds: 100));
          } else {
            desktopView(tester);
            await tester.pumpWidget(h.desktop(brightness));
            await tester.pump(const Duration(milliseconds: 250));
          }
          await tester.pump();
          final abort = find.byWidgetPredicate((widget) => widget is TapTextButton && widget.label == '中止…');
          final label = find.descendant(of: abort, matching: find.text('中止…'));
          final icon = find.descendant(
            of: find.byType(OperationBanner),
            matching: find.byWidgetPredicate((widget) => widget is TapIconView && widget.icon == TapIcon.gitMerge),
          );
          expect(tester.getRect(label).left, moreOrLessEquals(tester.getRect(icon).left, epsilon: 0.05));
          expect(tester.widget<Text>(label).style!.fontSize, moreOrLessEquals(12.0714, epsilon: 0.0001));
          expect(fillOf(tester, abort), isNull);
          expect(tester.widget<Text>(label).style!.color, c.mutedFg);
          final gesture = await pressOn(tester, abort, touch: touch);
          expect(fillOf(tester, abort), c.muted);
          expect(tester.widget<Text>(label).style!.color, c.fg2);
          // 手指滑走（取消）：不打開確認，底色與字色退回。
          await gesture.cancel();
          if (!touch) await gesture.removePointer();
          await tester.pump();
          expect(fillOf(tester, abort), isNull);
          expect(tester.widget<Text>(label).style!.color, c.mutedFg);
          expect(find.textContaining('会回到合并之前的样子'), findsNothing);
          await tester.pumpWidget(const SizedBox());
          h.dispose();
        });
      }
    }
  });

  // 網頁端 inspector 情境（TAB=终端）：鍵帽列 div.keybar [7,802.6 389×63.4]，上面蹲著像素寵物
  // i.keybar-perch 32×20、腳踩進鍵帽列上緣 2（y=784.6）；原位的右緣離鍵帽列右緣 22（牠會走開：兩次量到的 x 是 334、330）。
  testWidgets('终端：鍵帽列上方蹲著像素寵物（`.keybar-perch`），關掉「像素小图」時不畫', (tester) async {
    Pet.debugRandom = () => math.Random(1);
    addTearDown(() => Pet.debugRandom = null);
    final shell = Session.fromJson({
      'id': 'sh1',
      'projectId': 'p1',
      'title': '终端 1',
      'agent': 'shell',
      'createdAt': 1,
      'status': 'running',
      'parent': 's1',
    });
    Finder inShells(Finder finder) => find.descendant(of: find.byType(ShellsPanel), matching: finder);
    await phone(tester);
    for (final mascots in [true, false]) {
      final h = _Harness();
      h.view.value = h.view.value.patch(tab: InspectorTab.terminal);
      h.space.putShell(shell);
      await tester.pumpWidget(
        wrap(
          ViewPrefs(
            data: ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: false, keybar: true, mascots: mascots),
            child: h.build(),
          ),
          Brightness.light,
        ),
      );
      await tester.pump();
      if (mascots) {
        // 剛出來的那一格在原位（之後才走開）。
        final keys = tester.getRect(inShells(find.byType(KeyBar)));
        final art = tester.getRect(inShells(find.byType(MascotView)).first);
        expect(art.size, const Size(32, 20));
        expect(art.right, moreOrLessEquals(keys.right - 22, epsilon: 0.01));
        expect(art.bottom, moreOrLessEquals(keys.top + 2, epsilon: 0.01));
        expect(inShells(find.byType(Pet)), findsOneWidget);
      } else {
        expect(inShells(find.byType(KeyBar)), findsOneWidget);
        expect(inShells(find.byType(Pet)), findsNothing);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 11));
      h.dispose();
    }
  });

  testWidgets('撤销这段：先確認，0.6 秒後才按得下；送出那一段', (tester) async {
    await phone(tester);
    final h = _Harness();
    h.view.value = h.view.value.patch(diff: 'src/login.ts');
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    await tester.tap(find.text('撤销这段'));
    await tester.pump();
    expect(find.text('把这一段恢复成提交时的样子？'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 700));
    await tester.tap(find.text('撤销'));
    await tester.pump(const Duration(milliseconds: 100));
    final sent = h.api.requests.where((request) => request.$2.endsWith('/git/revert-hunk')).single;
    expect((sent.$3 as Map)['path'], 'src/login.ts');
    expect((sent.$3 as Map)['newStart'], 1);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  testWidgets('提交：寫了說明才按得下，送出勾著的檔案；取消勾選一個之後按鈕寫（1）', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('提交（2）'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('提交 token.ts'));
    await tester.pump();
    expect(find.text('提交（1）'), findsOneWidget);
    await tester.enterText(find.byType(EditableText), '修好登录');
    await tester.pump();
    await tester.tap(find.text('提交（1）'));
    await tester.pump(const Duration(milliseconds: 100));
    final sent = h.api.requests.where((request) => request.$2.endsWith('/git/commit')).single;
    expect(sent.$3, {
      'message': '修好登录',
      'paths': ['src/login.ts'],
      'amend': false,
      'push': false,
    });
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  for (final brightness in Brightness.values) {
    testWidgets('提交鈕靠右：手機跟勾選同一行；電腦的右側欄窄，換到下一行照舊靠右（${brightness.name}）', (tester) async {
      // 勾了幾個檔案照前面的測試留下的（沒勾的記在記憶體裡），照名稱的開頭找。
      Rect button(String label) => tester.getRect(
        find.ancestor(of: find.textContaining(RegExp('^$label（')), matching: find.byType(TapButton)).first,
      );
      // 手機（網頁端 402 寬：`.commit-row` 381 寬放得下，按鈕右緣在 392，跟勾選上下置中）。
      await phone(tester);
      final h = _Harness();
      await tester.pumpWidget(wrap(h.build(), brightness));
      await tester.pump(const Duration(milliseconds: 100));
      var commit = button('提交');
      var push = button('提交并推送');
      var check = tester.getRect(find.text('修改上一次提交'));
      expect(commit.right, moreOrLessEquals(392, epsilon: 0.5));
      expect(commit.left - push.right, moreOrLessEquals(6, epsilon: 0.5));
      expect(commit.center.dy, moreOrLessEquals(check.center.dy, epsilon: 0.5));
      await tester.pumpWidget(const SizedBox());
      h.dispose();

      // 電腦（網頁端 1280 寬：`.commit-row` 298 寬放不下，按鈕換到下一行、右緣在 1261，在勾選那一行下面 4）。
      desktopView(tester);
      final d = _Harness();
      await tester.pumpWidget(d.desktop(brightness));
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pump();
      commit = button('提交');
      push = button('提交并推送');
      check = tester.getRect(find.text('修改上一次提交'));
      expect(commit.right, moreOrLessEquals(1261, epsilon: 0.5));
      expect(commit.left - push.right, moreOrLessEquals(6, epsilon: 0.5));
      expect(push.top, greaterThan(check.bottom));
      await tester.pumpWidget(const SizedBox());
      d.dispose();
    });
  }

  testWidgets('改动：點行號寫評論，掛在那一行下面；底部攢著，「放进输入卡」整理成一段話後清掉', (tester) async {
    await phone(tester);
    final h = _Harness();
    h.view.value = h.view.value.patch(diff: 'src/login.ts');
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    // 點新增的第 2 行的行號：出現寫評論的框，沒寫字時「添加评论」按不下。
    await tester.tap(find.bySemanticsLabel('评论这一行 2'));
    await tester.pump();
    expect(find.text('只引用行号'), findsOneWidget);
    await tester.tap(find.text('添加评论'));
    await tester.pump();
    expect(find.bySemanticsLabel('编辑评论'), findsNothing);
    await tester.enterText(find.byType(EditableText), '这里要先判断空值');
    await tester.pump();
    await tester.tap(find.text('添加评论'));
    await tester.pump();
    expect(find.text('这里要先判断空值'), findsOneWidget);
    expect(find.text('1 条评论'), findsOneWidget);
    // 存在這台裝置。
    expect(h.prefs.diffComments('s1'), hasLength(1));
    // 評論從行號欄右邊開始（3.4em），右邊留 8；底部那一列 46 高。
    // 網頁端那一頁左邊多一條 1 的框線，各處的 x 比這裡多 1。
    expect(tester.getTopLeft(find.text('这里要先判断空值')).dx, closeTo(76.9, 0.5));
    expect(tester.getRect(find.bySemanticsLabel('删除评论')).right, closeTo(382, 0.5));
    expect(tester.getSize(find.byType(NotesTray)).height, closeTo(47, 0.5));
    await tester.tap(find.text('1 条评论'));
    await tester.pump();
    expect(find.text('login.ts:L2'), findsOneWidget);
    expect(find.text('全部删除'), findsOneWidget);
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/inspector_notes_light.png'));
    // 改評論：按鈕寫「保存」，沒有「只引用行号」。
    await tester.tap(find.bySemanticsLabel('编辑评论'));
    await tester.pump();
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('只引用行号'), findsNothing);
    await tester.enterText(find.byType(EditableText), '改成提前返回');
    await tester.pump();
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(find.text('改成提前返回'), findsNWidgets(2));
    await tester.tap(find.text('放进输入卡'));
    await tester.pump();
    expect(h.sent, ['我看了改动，有 1 条意见：\n1. src/login.ts:L2\n   > if (!password) throw new Error("需要密码");\n   改成提前返回']);
    expect(find.byType(NotesTray), findsNothing);
    expect(h.prefs.diffComments('s1'), isEmpty);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  testWidgets('改动：「只引用行号」把檔案與行號放進輸入卡；清單上寫著檔案有幾條評論', (tester) async {
    await phone(tester);
    final h = _Harness();
    h.view.value = h.view.value.patch(diff: 'src/login.ts');
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    // 刪掉的那一行是改動前的行號。
    await tester.tap(find.bySemanticsLabel('评论这一行 1').first);
    await tester.pump();
    await tester.tap(find.text('只引用行号'));
    await tester.pump();
    expect(h.references, ['src/login.ts:L1（改动前）']);
    expect(find.byType(NoteEditor), findsNothing);
    await tester.tap(find.bySemanticsLabel('评论这一行 3'));
    await tester.pump();
    await tester.enterText(find.byType(EditableText), '为什么要 trim');
    await tester.pump();
    await tester.tap(find.text('添加评论'));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('返回改动'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.bySemanticsLabel(RegExp('login.ts src 1 条评论')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  testWidgets('改动：長按檔案打開跟「⋯」同一個選單', (tester) async {
    await phone(tester);
    final h = _Harness();
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.longPress(find.text('login.ts'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('查看整个文件'), findsOneWidget);
    expect(find.text('放弃更改…'), findsOneWidget);
    // 長按不算點擊：沒有打開 diff。
    expect(h.view.value.diff, isNull);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  /// 電腦的右側欄（1280×860，固定在右邊），打開 [tab] 那一頁。
  Future<_Harness> desk(WidgetTester tester, InspectorTab tab, {Brightness brightness = Brightness.light}) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final h = _Harness(tab == InspectorTab.git ? resultEvents : null);
    h.view.value = h.view.value.patch(tab: tab);
    await tester.pumpWidget(
      desktopWrap(
        Builder(
          builder: (context) => ColoredBox(
            color: TapTheme.colorsOf(context).bg,
            child: Align(
              alignment: Alignment.centerRight,
              child: InspectorPanel(
                data: InspectorData(
                  space: h.space,
                  session: session,
                  onMissing: h.missing.add,
                  feed: Fixed(h.list ?? events),
                  available: true,
                  git: h.git,
                  prefs: h.prefs,
                ),
                view: h.view,
                room: 1008,
                floating: false,
                onClose: () {},
              ),
            ),
          ),
        ),
        brightness,
      ),
    );
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    return h;
  }

  /// 按一下滑鼠右鍵（游標在 [at]）。
  Future<void> rightClick(WidgetTester tester, Offset at) async {
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await mouse.addPointer(location: at);
    await mouse.down(at);
    await mouse.up();
    await mouse.removePointer();
    // 選單在這一格才畫出來，下一格起淡入（160ms）。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// 右鍵選單的框（有陰影的那一個 Container）在畫面上的位置。
  Rect menuRect(WidgetTester tester, String item) => tester.getRect(
    find
        .ancestor(
          of: find.text(item),
          matching: find.byWidgetPredicate(
            (widget) => widget is Container && (widget.decoration as BoxDecoration?)?.boxShadow != null,
          ),
        )
        .first,
  );

  for (final brightness in Brightness.values) {
    testWidgets('電腦：改动的檔案按右鍵，游標旁邊浮出右鍵選單（${brightness.name}）', (tester) async {
      final h = await desk(tester, InspectorTab.changes, brightness: brightness);
      final row = tester.getRect(find.text('login.ts'));
      final at = Offset(row.left + 60, row.center.dy);
      await rightClick(tester, at);
      expect(find.text('标为已看'), findsOneWidget);
      expect(find.text('查看整个文件'), findsOneWidget);
      expect(find.text('放弃更改…'), findsOneWidget);
      // 右鍵選單收斂為 192 寬，此游標位置右側可容納，左緣對齊游標。
      final menu = menuRect(tester, '标为已看');
      expect([menu.left, menu.top], [closeTo(at.dx, 0.6), closeTo(at.dy, 0.6)]);
      expect([menu.width, menu.height], [closeTo(192, 0.6), closeTo(108, 1.0)]);
      // 不是點擊：沒有打開 diff。
      expect(h.view.value.diff, isNull);
      await expectLater(
        find.byType(MaterialApp),
        matchesGoldenFile('goldens/changes_menu_desktop_${brightness.name}.png'),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });
  }

  testWidgets('電腦：改动的「⋯」打開同一個右鍵選單，在按鈕右下角往左 4、往下 2（放不下時右緣貼著那裡）', (tester) async {
    final h = await desk(tester, InspectorTab.changes);
    final more = find.bySemanticsLabel('login.ts 的操作');
    final button = tester.getRect(more);
    await tester.tap(more, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final menu = menuRect(tester, '查看整个文件');
    expect([menu.right, menu.top], [closeTo(button.right - 4, 0.6), closeTo(button.bottom + 2, 0.6)]);
    // 鍵盤：一打開焦點就在第一項，下鍵到「查看整个文件」、Enter 打開預覽。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('查看整个文件'), findsNothing);
    expect(h.view.value.file, isNotNull);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  testWidgets('電腦：Git 的提交按右鍵，游標旁邊浮出它的選單', (tester) async {
    final h = await desk(tester, InspectorTab.git);
    await tester.pump(const Duration(milliseconds: 100));
    // 照網頁端量的在那一列的中間按右鍵（右邊放不下，選單翻到游標左邊）。
    final panel = tester.getRect(find.byType(InspectorPanel));
    final at = Offset(panel.center.dx, tester.getRect(find.text('init')).center.dy);
    await rightClick(tester, at);
    expect(find.text('复制哈希'), findsOneWidget);
    expect(find.text('将 main 重置到这里…'), findsOneWidget);
    // 電腦版右鍵選單至少 192 寬（依最長項目撐開至約 201.2），右邊放不下時右緣貼著游標。
    final menu = menuRect(tester, '复制哈希');
    expect([menu.right, menu.top, menu.width], [closeTo(at.dx, 0.6), closeTo(at.dy, 0.6), closeTo(201.2, 1.0)]);
    expect(menu.height, closeTo(246, 2.0));
    expect(h.view.value.commit, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    h.dispose();
  });

  for (final brightness in lightOnly) {
    testWidgets('電腦：Git 頂欄的「推送」照右鍵選單畫，貼著按鈕往下 4、320 寬，右邊放不下時貼著畫面右緣（${brightness.name}）', (tester) async {
      final h = await desk(tester, InspectorTab.git, brightness: brightness);
      await tester.pump(const Duration(milliseconds: 100));
      final button = tester.getRect(find.bySemanticsLabel('推送'));
      await tester.tap(find.bySemanticsLabel('推送'), kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // 網頁端（desk-gitpush-desktop-light.txt）：推送鈕 [1210,107 27×28]，div.context-menu.is-form [952,139 320×90.8]
      // （ActionMenu 的 dropdown：左上角在按鈕左下往下 4，右邊放不下時右緣離畫面 8）；上面一列只有置中的「推送」。
      final menu = menuRect(tester, '推送 1 个提交');
      expect(menu.top, closeTo(button.bottom + 4, 0.6));
      expect(menu.width, closeTo(288, 0.6));
      expect(menu.right, closeTo(1280 - 8, 0.6));
      final head = find.byType(LevelHead);
      expect(find.descendant(of: head, matching: find.text('推送')), findsOneWidget);
      expect(find.descendant(of: head, matching: find.bySemanticsLabel(RegExp('返回'))), findsNothing);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/git_push_desktop_${brightness.name}.png'));
      // 「其他推送方式…」推進下一層：左上返回「推送」。
      await tester.tap(find.text('其他推送方式…'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.bySemanticsLabel('推送').evaluate().length, greaterThanOrEqualTo(2), reason: '返回鍵寫上一層的名稱');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      h.dispose();
    });
  }

  testWidgets('電腦：获取失敗時在获取鈕底下照右鍵選單說明原因（上面一列「未完成」、表單的 320 寬）', (tester) async {
    final h = await desk(tester, InspectorTab.git);
    h.api.fetchError = const ApiError('无法连接到 origin', 400);
    await tester.pump(const Duration(milliseconds: 100));
    final button = tester.getRect(find.bySemanticsLabel('获取'));
    await tester.tap(find.bySemanticsLabel('获取'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.descendant(of: find.byType(LevelHead), matching: find.text('未完成')), findsOneWidget);
    final menu = menuRect(tester, '未完成');
    expect(menu.top, closeTo(button.bottom + 4, 0.6));
    expect(menu.width, closeTo(288, 0.6));
    // 原因（`.git-error`）直接接在那一層裡，左邊離選單 4.5（框 1、內距 3.5）、上面接在標題列下面 3。
    final error = tester.getRect(find.byType(GitErrorView));
    expect(error.left - menu.left, closeTo(4.5, 0.05));
    expect(error.width, closeTo(279, 0.05));
    final head = tester.getRect(find.descendant(of: find.byType(LevelHead), matching: find.byType(DecoratedBox)).first);
    expect(error.top - head.bottom, closeTo(3, 0.05));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    h.dispose();
  });

  testWidgets('電腦：推送預覽的內距照 CSS 像素（目標那一行 6 10 4、提交清單左右 10、一列 8 2）', (tester) async {
    final h = await desk(tester, InspectorTab.git);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.bySemanticsLabel('推送'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 網頁端（desk 情境 `PUSH_PREVIEW=1 PRESS=button.git-tool@2`，desk-git-preview-desktop-light.txt）：選單 [952,139 320×216]，
    // p.git-push-target [957,184 310×29.5]（「main」從 967），ul.git-push-commits [967,213.5 290×57.5]（上下一條線），
    // 那一則 li 的內距 8 2（說明從 969、222.5），「推送 1 个提交」[957,277 310×32]（清單下面隔 6）。
    final menu = menuRect(tester, '推送 1 个提交');
    // 最近的那一個有陰影的框（右側欄的卡片也有陰影）。
    final inMenu = find
        .ancestor(
          of: find.text('推送 1 个提交'),
          matching: find.byWidgetPredicate(
            (widget) => widget is Container && (widget.decoration as BoxDecoration?)?.boxShadow != null,
          ),
        )
        .first;
    final branch = tester.getRect(find.descendant(of: inMenu, matching: find.text('main')));
    expect(branch.left - menu.left, closeTo(14.5, 0.05));
    // 清單的框（上下兩條線；Semantics 的範圍連外距一起算）。
    final list = tester.getRect(
      find.descendant(of: find.bySemanticsLabel('要推送的提交'), matching: find.byType(DecoratedBox)).first,
    );
    expect(list.left - menu.left, closeTo(14.5, 0.05));
    expect(list.width, closeTo(259, 0.05));
    expect(list.top - branch.bottom, closeTo(4, 0.6));
    final subject = tester.getRect(find.descendant(of: inMenu, matching: find.text('修好登录')));
    expect(subject.left - list.left, closeTo(2, 0.05));
    expect(subject.top - list.top, closeTo(9, 0.05), reason: '上面的線 1、那一則的內距 8');
    final push = tester.getRect(find.bySemanticsLabel('推送 1 个提交').first);
    expect(push.top - list.bottom, closeTo(6, 0.05));
    expect(push.height, closeTo(30, 0.05));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    h.dispose();
  });

  testWidgets('電腦：從這裡新建分支的表單 320 寬，內距 4 6 6、輸入框 38 高、欄位隔 10；沒建成的原因緊接在表單下面', (tester) async {
    final h = await desk(tester, InspectorTab.git);
    h.api.branchError = const ApiError('已经有叫「main」的分支', 400);
    await tester.pump(const Duration(milliseconds: 100));
    final panel = tester.getRect(find.byType(InspectorPanel));
    await rightClick(tester, Offset(panel.center.dx, tester.getRect(find.text('init')).center.dy));
    await tester.tap(find.text('从这里新建分支…'));
    await tester.pump();
    // 右鍵選單換層時寬高平滑變化（240ms）：等它到位。
    await tester.pump(const Duration(milliseconds: 300));
    // 網頁端（desk 情境 `RIGHT=.git-row ITEM=新建分支`，desk-git-form-desktop-light.txt）：div.context-menu.is-form 320 寬，
    // form.git-form [797,241 310×188.3]（內距 4 6 6），「分支名称」[803,245]、input [803,268.8 298×38]（隔 5），說明在
    // 輸入框下面 10，按鈕 28 高。
    final menu = menuRect(tester, '分支名称');
    expect(menu.width, closeTo(288, 0.05));
    final label = tester.getRect(find.text('分支名称'));
    final field = tester.getRect(
      find.ancestor(of: find.byType(EditableText), matching: find.byType(AnimatedContainer)).first,
    );
    expect(label.left - menu.left, closeTo(10.5, 0.05));
    expect(field.left - menu.left, closeTo(10.5, 0.05));
    expect(field.width, closeTo(267, 0.05));
    expect(field.height, closeTo(38, 0.05));
    expect(field.top - label.bottom, closeTo(5, 0.6));
    expect(tester.getRect(find.textContaining('作为最后一个提交')).top - field.bottom, closeTo(10, 0.05));
    final create = tester.getRect(find.bySemanticsLabel('创建'));
    expect(create.height, closeTo(28, 0.05));
    expect(menu.right - create.right, closeTo(10.5, 0.05));
    await tester.enterText(find.byType(EditableText), 'main');
    await tester.pump();
    await tester.tap(find.text('创建'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final error = tester.getRect(find.byType(GitErrorView));
    expect(error.left - menu.left, closeTo(4.5, 0.05));
    expect(error.width, closeTo(279, 0.05));
    expect(error.top - tester.getRect(find.bySemanticsLabel('创建')).bottom, closeTo(6, 0.05));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    h.dispose();
  });

  testWidgets('電腦：拉取要選合併或變基時，在拉取鈕底下照右鍵選單列出，上面一列是「拉取」', (tester) async {
    final h = await desk(tester, InspectorTab.git);
    await tester.pump(const Duration(milliseconds: 100));
    final button = tester.getRect(find.bySemanticsLabel('拉取'));
    await tester.tap(find.bySemanticsLabel('拉取'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final menu = menuRect(tester, '合并');
    expect(menu.top, closeTo(button.bottom + 4, 0.6));
    expect(find.descendant(of: find.byType(LevelHead), matching: find.text('拉取')), findsOneWidget);
    await tester.tap(find.text('合并'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      [
        for (final (method, path, body) in h.api.requests)
          if (method == 'POST') '${path.substring(path.indexOf('/git/') + 5)} ${jsonEncode(body)}',
      ],
      ['pull {}', 'pull {"mode":"merge"}'],
    );
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    h.dispose();
  });

  testWidgets('電腦：推送那一層 Tab 在項目之間移動、移出最後一項收起；拉取的選擇那一層 Tab 收起（網頁端 git-keys.mjs）', (tester) async {
    final h = await desk(tester, InspectorTab.git);
    await tester.pump(const Duration(milliseconds: 100));
    // 有焦點的那一項（Git 選單的一列）寫的字。
    String? focused() =>
        FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<GitMenuItem>()?.label;
    await tester.tap(find.bySemanticsLabel('推送'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 網頁端：推送那一層（render）方向鍵移到「推送 1 个提交」，Tab 移到「其他推送方式…」、選單還開著，再按 Tab 收起。
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(focused(), '推送 1 个提交');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    expect(focused(), '其他推送方式…');
    expect(find.text('修好登录'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('修好登录'), findsNothing);
    // 拉取要選合併或變基：只列項目的一層（網頁端的 items），Tab 一按就收起。
    await tester.tap(find.bySemanticsLabel('拉取'), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('合并'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('合并'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
    h.dispose();
  });

  testWidgets('電腦：文件預覽按右鍵，「编辑」與「复制路径」', (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
      return null;
    });
    final h = await desk(tester, InspectorTab.files);
    h.view.value = h.view.value.patch(file: const FileTarget.file('src/login.ts'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    // 右邊放不下 192 寬選單時翻到游標左邊。
    final bar = tester.getRect(find.text('在新窗口打开'));
    final at = Offset(1280 - 190, bar.bottom + 40);
    await rightClick(tester, at);
    expect(find.text('复制路径'), findsOneWidget);
    final menu = menuRect(tester, '复制路径');
    expect(
      [menu.right, menu.top, menu.width, menu.height],
      [closeTo(at.dx, 0.6), closeTo(at.dy, 0.6), closeTo(192, 0.6), closeTo(69, 1.0)],
    );
    // 點選單裡的一項用一般的點擊（測試的滑鼠是同一個裝置：點過之後再按右鍵會觸發 MouseTracker 的斷言）。
    await tester.tap(find.text('复制路径'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(copied, 'src/login.ts');
    await rightClick(tester, at);
    // 選單裡的「编辑」跟上面那一列的「编辑」一樣：換成編輯器。
    await tester.tap(find.descendant(of: find.byType(Overlay), matching: find.text('编辑')).last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('编辑中'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  group('Git', () {
    /// 送出的寫入（POST）：路徑的最後一段與內容。
    /// 寫成「路徑 內容的 JSON」才比得了（紀錄裡的 Map 不會逐項比對）。
    List<String> posts(_Harness h) => [
      for (final (method, path, body) in h.api.requests)
        if (method == 'POST') '${path.substring(path.indexOf('/git/') + 5)} ${jsonEncode(body)}',
    ];

    Future<_Harness> open(WidgetTester tester) async {
      await phone(tester);
      final h = _Harness(resultEvents);
      h.view.value = h.view.value.patch(tab: InspectorTab.git);
      await tester.pumpWidget(wrap(h.build(), Brightness.light));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      return h;
    }

    testWidgets('手機：提交詳情，「⋯」往上 6（標題那一列 25.6 高），時間照 zh-SG 寫「2026年11月14日 03:06」', (tester) async {
      await withClock(Clock.fixed(DateTime(2026, 11, 14, 5, 6)), () async {
        await phone(tester);
        final h = _Harness(resultEvents);
        h.view.value = h.view.value.patch(tab: InspectorTab.git, commit: commitHash);
        await tester.pumpWidget(wrap(h.build(), Brightness.light));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump();
        expect(find.text('2026年11月14日 03:06 · 2小时前', findRichText: true), findsOneWidget);
        double top(String text) => tester.getRect(find.text(text, findRichText: true).first).top;
        // 網頁端（402 寬）：標題 70、「main」108.6、作者 148.3、时间 171.8、哈希 195.2、「2 个文件」242.2；「⋯」在 (364.4, 64)。
        expect(top('init'), moreOrLessEquals(70, epsilon: 0.5));
        expect(top('main'), moreOrLessEquals(108.6, epsilon: 1));
        expect(top('作者'), moreOrLessEquals(148.3, epsilon: 1));
        expect(top('时间'), moreOrLessEquals(171.8, epsilon: 1));
        expect(top('哈希'), moreOrLessEquals(195.2, epsilon: 1));
        expect(top('2 个文件'), moreOrLessEquals(242.2, epsilon: 2));
        final more = tester.getRect(find.bySemanticsLabel('提交的操作'));
        expect(more.left, moreOrLessEquals(364.4, epsilon: 0.1));
        expect(more.top, moreOrLessEquals(64, epsilon: 0.1));
        await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/inspector_commit_light.png'));
        await tester.pumpWidget(const SizedBox());
        h.dispose();
      });
    });

    testWidgets('手機：分支按鈕推入一頁；點分支看它的操作，合併先確認再送出', (tester) async {
      final h = await open(tester);
      // 整頁的截圖照 1 倍（跟網頁端量的參考圖同一個大小）。
      tester.view.physicalSize = const Size(402, 874);
      tester.view.devicePixelRatio = 1;
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('分支：main'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('更新代码'), findsOneWidget);
      expect(find.text('提交代码…'), findsOneWidget);
      expect(find.text('本地分支（2）'), findsOneWidget);
      expect(find.text('远程分支（1）'), findsOneWidget);
      // 跟網頁端同一份清單：推送排在最前面（狀態列的分支小選單也是這一份）。
      expect(tester.getTopLeft(find.text('推送…')).dy, lessThan(tester.getTopLeft(find.text('更新代码')).dy));
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/git_branches_light.png'));
      // 搜尋同時篩選分支與操作。
      await tester.enterText(find.byType(EditableText), 'feat');
      await tester.pump();
      expect(find.text('更新代码'), findsNothing);
      expect(find.text('本地分支（1）'), findsOneWidget);
      await tester.tap(find.text('feature'));
      await tester.pump();
      expect(find.text('切换到此分支'), findsOneWidget);
      expect(find.text('删除分支…'), findsOneWidget);
      await tester.tap(find.text('将 feature 合并到 main'));
      await tester.pump();
      expect(find.textContaining('确定将 feature 合并到当前分支 main 吗？'), findsOneWidget);
      await tester.tap(find.text('合并'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(posts(h), ['merge {"branch":"feature"}']);
      // 做完收起那一頁。
      expect(find.text('本地分支（1）'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      h.dispose();
    });

    for (final brightness in lightOnly) {
      testWidgets('手機：Git 頂欄的「推送」照右鍵選單畫，貼著按鈕往下 4、320 寬，右邊放不下時離畫面右緣 8（${brightness.name}）', (tester) async {
        await phone(tester);
        final h = _Harness(resultEvents);
        h.view.value = h.view.value.patch(tab: InspectorTab.git);
        await tester.pumpWidget(wrap(h.build(), brightness));
        // 整頁的截圖照 1 倍（跟網頁端量的參考圖同一個大小）。
        tester.view.physicalSize = const Size(402, 874);
        tester.view.devicePixelRatio = 1;
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump();
        final button = tester.getRect(find.bySemanticsLabel('推送'));
        await tester.tap(find.bySemanticsLabel('推送'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        // 網頁端（inspector 情境 `TAB=Git PRESS=button.git-tool@2 PUSH_PREVIEW=1`，inspector-push-phone-light.txt）：推送鈕
        // [311,67 57×26]，div.context-menu.is-form [74,97 320×243.1]（左上角在按鈕左下往下 4，右緣離畫面 8）；上面一列
        // header.level-head [79,102 310×44]，「main → origin/main」那一行從 156 起，「推送 1 个提交」[79,238.1 310×44]、
        // 「其他推送方式…」[79,291.1 310×44]（觸控的一列 44）。
        final menu = menuRect(tester, '推送 1 个提交');
        expect(menu.top, closeTo(button.bottom + 4, 0.05));
        expect([menu.left, menu.width, menu.right], [closeTo(134, 0.05), closeTo(260, 0.05), closeTo(402 - 8, 0.05)]);
        expect(menu.height, closeTo(211, 2));
        final head = tester.getRect(
          find.descendant(of: find.byType(LevelHead), matching: find.byType(DecoratedBox)).first,
        );
        expect(
          [head.left, head.top, head.width, head.height],
          [closeTo(138.5, 0.05), closeTo(101.5, 0.05), closeTo(251, 0.05), closeTo(34, 0.05)],
        );
        expect(
          find.descendant(of: find.byType(LevelHead), matching: find.bySemanticsLabel(RegExp('返回'))),
          findsNothing,
        );
        final inMenu = find
            .ancestor(
              of: find.text('推送 1 个提交'),
              matching: find.byWidgetPredicate(
                (widget) => widget is Container && (widget.decoration as BoxDecoration?)?.boxShadow != null,
              ),
            )
            .first;
        expect(tester.getRect(find.descendant(of: inMenu, matching: find.text('main'))).top, closeTo(144.5, 0.5));
        final push = tester.getRect(find.bySemanticsLabel('推送 1 个提交').first);
        expect(
          [push.left, push.top, push.width, push.height],
          [closeTo(138.5, 0.05), closeTo(226.5, 2), closeTo(251, 0.05), closeTo(34, 0.05)],
        );
        final other = tester.getRect(find.bySemanticsLabel('其他推送方式…').first);
        expect([other.top - push.bottom, other.height], [closeTo(9, 0.05), closeTo(34, 0.05)]);
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('goldens/git_push_phone_${brightness.name}.png'));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 5));
        h.dispose();
      });
    }

    testWidgets('推送：先在按鈕下面看要推送的提交，再推送', (tester) async {
      final h = await open(tester);
      await tester.tap(find.bySemanticsLabel('推送'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('origin/main'), findsOneWidget);
      expect(find.text('修好登录'), findsOneWidget);
      expect(find.text('其他推送方式…'), findsOneWidget);
      await tester.tap(find.text('推送 1 个提交'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(posts(h), ['push {"branch":null,"force":false,"remote":null}']);
      expect(find.text('修好登录'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      h.dispose();
    });

    testWidgets('拉取：本地與上游各有新的提交時，在按鈕下面選合併或變基', (tester) async {
      final h = await open(tester);
      await tester.tap(find.bySemanticsLabel('拉取'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('本地和 origin/main 各有新的提交（本地 1 个、远程 2 个），无法直接快进。'), findsOneWidget);
      await tester.tap(find.text('合并'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(posts(h), ['pull {}', 'pull {"mode":"merge"}']);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      h.dispose();
    });

    testWidgets('長按提交打開它的選單：從這裡新建分支（選單裡的表單）', (tester) async {
      final h = await open(tester);
      await tester.longPress(find.text('init'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('复制哈希'), findsOneWidget);
      expect(find.text('拣选'), findsOneWidget);
      // 長按不算點擊：沒有打開那個提交。
      expect(h.view.value.commit, isNull);
      await tester.tap(find.text('从这里新建分支…'));
      await tester.pump();
      // 右鍵選單換層時寬高平滑變化（240ms），過場中還沒長出來的部分點不到：等它到位。
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('以 a09cf76 作为最后一个提交'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), 'fix/login');
      await tester.pump();
      await tester.tap(find.text('创建'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(posts(h), [
        'branches {"name":"fix/login","start":"a09cf76aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","checkout":true}',
      ]);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      h.dispose();
    });

    testWidgets('看哪些分支的提交、搜尋提交（打字停下才查）', (tester) async {
      final h = await open(tester);
      List<String> logs() => [
        for (final (_, path, _) in h.api.requests)
          if (path.contains('/git/log?')) path.substring(path.indexOf('?') + 1),
      ];
      expect(logs(), ['scope=all&skip=0&limit=200']);
      await tester.tap(find.bySemanticsLabel('本地'));
      await tester.pump();
      expect(h.view.value.logScope, LogScope.local);
      expect(logs().last, 'scope=local&skip=0&limit=200');
      await tester.tap(find.bySemanticsLabel('搜索提交'));
      await tester.pump();
      await tester.enterText(find.byType(EditableText), 'login');
      await tester.pump(const Duration(milliseconds: 100));
      expect(logs(), hasLength(2));
      await tester.pump(const Duration(milliseconds: 300));
      expect(h.view.value.logQuery, 'login');
      expect(logs().last, 'scope=local&skip=0&limit=200&query=login');
      await tester.tap(find.bySemanticsLabel('清除搜索'));
      await tester.pump();
      expect(h.view.value.logQuery, '');
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });
  });

  testWidgets('详情：用量与上下文（花費、組成、按模型、每一輪、活動），收起的段落記在偏好；权限与设置', (tester) async {
    await phone(tester);
    final h = _Harness([
      ...resultEvents,
      UserEvent(uuid: 'u2', at: 90000, text: '再跑一次测试'),
      ToolEvent(uuid: 'a3', at: 91000, id: 't2', name: 'Bash', summary: 'npm test'),
      ResultEvent(uuid: 'r3', at: 95000, id: 't2', ok: true, text: '13 passed'),
      AssistantEvent(uuid: 'a4', at: 95500, text: '测试都通过了。', model: 'claude-opus-5-5'),
      TurnEvent(at: 96000, ms: 6000, cost: 0.02),
    ]);
    h.view.value = h.view.value.patch(tab: InspectorTab.details);
    final pages = <String>[];
    final jumps = <String>[];
    h.onManage = pages.add;
    h.onJump = jumps.add;
    await withClock(Clock.fixed(DateTime(2026, 11, 12, 10)), () async {
      await tester.pumpWidget(wrap(h.build(), Brightness.light));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(seconds: 3));
      await tester.pump();
    });
    // 「会话信息」位於最上方，「用量与上下文」緊接其下。
    expect(tester.getRect(find.text('用量与上下文')).top, greaterThan(tester.getRect(find.text('会话信息')).bottom));
    // 会话信息：权限与设置（本会话允许 1 条），點了打開「管理会话」的「权限」。
    final manage = find.text('本会话允许 1 条 · 管理');
    expect(tester.getRect(manage).left, greaterThan(tester.getRect(find.text('权限与设置')).right));
    expect(
      tester.getRect(find.ancestor(of: manage, matching: find.byType(TapTextButton))).height,
      moreOrLessEquals(31.6, epsilon: 0.05),
    );
    await tester.tap(find.bySemanticsLabel('本会话允许 1 条 · 管理'));
    expect(pages, ['permissions']);

    // 用量与上下文：捲到可見後驗證 KPI、構成切換、按模型與每輪活動。
    await tester.scrollUntilVisible(find.bySemanticsLabel('Token'), 200);
    await tester.pump();
    expect(find.text('估算花费'), findsOneWidget);
    expect(find.text('1.88k tokens'), findsOneWidget);
    expect(find.text('2 轮'), findsOneWidget);
    expect(tester.getTopLeft(find.text('2 轮')).dy, greaterThan(tester.getBottomLeft(find.text('1.88k tokens')).dy));
    expect(find.text('第 2 轮'), findsOneWidget);
    expect(find.text('缓存命中 0.00%'), findsOneWidget);
    expect(find.text('按模型'), findsOneWidget);
    expect(find.text('Opus 5.5'), findsOneWidget);
    expect(find.text('每轮花费'), findsOneWidget);
    expect(find.text('活动'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Token'));
    await tester.pump();
    expect(find.text('1.54k'), findsOneWidget);
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/inspector_usage_light.png'));
    // 兩輪：讀出列寫最後一輪，捲到可見後點「定位」跳過去。
    expect(find.text('再跑一次测试'), findsOneWidget);
    await tester.scrollUntilVisible(find.bySemanticsLabel('定位'), 200);
    await tester.tap(find.bySemanticsLabel('定位'));
    expect(jumps, ['u-u2']);
    // 收起「用量与上下文」：記在偏好裡。
    await tester.scrollUntilVisible(find.bySemanticsLabel(RegExp('^用量与上下文')), -200);
    await tester.tap(find.bySemanticsLabel(RegExp('^用量与上下文')));
    await tester.pump();
    expect(h.prefs.detailsFolded, {'usage'});
    expect(find.text('估算花费'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  testWidgets('详情只保留会话信息与用量；文件樹手機每列 31.6 加 1、電腦每列 30 加 1', (tester) async {
    await phone(tester);
    final h = _Harness();
    h.view.value = h.view.value.patch(tab: InspectorTab.details);
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(find.text('会话信息'), findsOneWidget);
    expect(find.text('打开改动'), findsNothing);
    expect(find.text('这一轮读过'), findsNothing);
    expect(find.text('产出的文件'), findsNothing);
    await tester.pumpWidget(const SizedBox());

    // 文件樹（手機）：每列 31.6，隔 1。
    h.view.value = h.view.value.patch(tab: InspectorTab.files);
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    var src = tester.getRect(find.text('src'));
    var readme = tester.getRect(find.text('README.md'));
    expect(readme.top - src.top, moreOrLessEquals(31.6 + 1, epsilon: 0.1));
    await tester.pumpWidget(const SizedBox());
    h.dispose();

    // 電腦：每列 30，隔 1（畫面上就是網頁端的 CSS 像素）。
    desktopView(tester);
    final d = _Harness();
    d.view.value = d.view.value.patch(tab: InspectorTab.files);
    await tester.pumpWidget(d.desktop(Brightness.light));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    src = tester.getRect(find.text('src'));
    readme = tester.getRect(find.text('README.md'));
    expect(readme.top - src.top, moreOrLessEquals(30 + 1, epsilon: 0.1));
    await tester.pumpWidget(const SizedBox());
    d.dispose();
  });

  for (final brightness in Brightness.values) {
    testWidgets('详情：会话信息最后一列是「恢复命令」（等宽字），点了复制整条命令（${brightness.name}）', (tester) async {
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map)['text'] as String);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      const command = 'claude --resume 72c2a59f-4d91-4b8e-9f0a-1c2d3e4f5a6b';
      final resumable = Session.fromJson({...session.raw, 'agentSessionId': '72c2a59f-4d91-4b8e-9f0a-1c2d3e4f5a6b'});
      // 「运行时长」「开始于」照現在的時刻寫：固定成會話開始後一小時。
      await withClock(Clock.fixed(DateTime(2026, 11, 12, 10)), () async {
        await phone(tester);
        final h = _Harness();
        h.view.value = h.view.value.patch(tab: InspectorTab.details);
        h.subject = resumable;
        await tester.pumpWidget(wrap(h.build(), brightness));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump();
        final row = find.bySemanticsLabel('复制 $command');
        await tester.scrollUntilVisible(row, 200);
        await tester.pump();
        // 「会话 ID」的下一列（Bento 分組屬性卡內），命令用等寬字。
        final id = tester.getRect(find.text('会话 ID'));
        final resume = tester.getRect(find.text('恢复命令'));
        expect(resume.top, greaterThan(id.bottom));
        expect(resume.top - id.top, lessThan(48));
        expect(tester.widget<Text>(find.text(command)).style!.fontFamily, 'Inconsolata');
        await expectLater(
          find.byType(Inspector),
          matchesGoldenFile('goldens/inspector_details_info_${brightness.name}.png'),
        );
        await tester.tap(row);
        await tester.pump();
        expect(copied, [command]);
        expect(find.bySemanticsLabel('已复制'), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpWidget(const SizedBox());
        h.dispose();

        // 電腦：一樣在最後一列。
        desktopView(tester);
        final d = _Harness();
        d.view.value = d.view.value.patch(tab: InspectorTab.details);
        d.subject = resumable;
        await tester.pumpWidget(d.desktop(brightness));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();
        await tester.scrollUntilVisible(find.bySemanticsLabel('复制 $command'), 200);
        await tester.pump();
        expect(find.text('恢复命令'), findsOneWidget);
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/inspector_details_info_desktop_${brightness.name}.png'),
        );
        await tester.pumpWidget(const SizedBox());
        d.dispose();
      });
    });
  }

  testWidgets('详情：输入卡上刚改、CLI 还没回报的模型、思考强度与审批模式先照改的写，速度那一列跟着模型出现', (tester) async {
    await phone(tester);
    final h = _Harness();
    h.view.value = h.view.value.patch(tab: InspectorTab.details);
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    // 紀錄裡還沒有模型：标题写 CLI 的名称，会话信息里没有模型、速度。
    expect(find.text('模型'), findsNothing);
    expect(find.text('速度'), findsNothing);
    await tester.pumpWidget(const SizedBox());

    // 輸入卡上剛換成 Sonnet 5、High、自动接受编辑，也剛切了快速模式：「速度」照剛切的寫 Fast（跟輸入卡的膠囊一致）。
    h.overrides = const OptionOverride(model: 'Sonnet 5', effort: 'high', mode: 'acceptEdits', fast: true);
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    final details = find.byType(DetailsPanel);
    expect(find.descendant(of: details, matching: find.text('Sonnet 5')), findsNWidgets(2));
    expect(find.descendant(of: details, matching: find.text('High')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('Accept edits')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('Fast')), findsOneWidget);
    expect(find.descendant(of: details, matching: find.text('Standard')), findsNothing);
    await tester.pumpWidget(const SizedBox());

    // 剛關掉快速模式：照剛切的寫 Standard。
    h.overrides = const OptionOverride(model: 'Sonnet 5', fast: false);
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(find.descendant(of: find.byType(DetailsPanel), matching: find.text('Standard')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  testWidgets('文件：文字檔的預覽列有「在新窗口打开」與「编辑」，改了存回去（帶著讀到的版本），關掉回到預覽', (tester) async {
    await phone(tester);
    final h = _Harness();
    h.view.value = h.view.value.patch(tab: InspectorTab.files, file: const FileTarget.file('src/login.ts'));
    await tester.pumpWidget(wrap(h.build(), Brightness.light));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    // 「在新窗口打开」把預覽網址交給系統的瀏覽器（網頁端是新分頁）。
    final opened = <Uri>[];
    final original = urlLauncher;
    addTearDown(() => urlLauncher = original);
    urlLauncher = (uri) async {
      opened.add(uri);
      return true;
    };
    await tester.tap(find.text('在新窗口打开'));
    expect(opened.single.path, '/api/v1/preview/p1/login.ts');
    await tester.tap(find.text('编辑'));
    await tester.pump();
    await tester.pump();
    expect(find.text('编辑中'), findsOneWidget);
    // 程式碼編輯器：行號、TypeScript 上色、目前那一行（對照網頁端 editor-login-phone-light）。
    await tester.pump(const Duration(milliseconds: 100));
    await expectLater(find.byType(Inspector), matchesGoldenFile('goldens/inspector_file_edit_light.png'));
    // 原文是程式碼編輯器（ui/code_editor.dart）：換掉整份內容（打字的細節在 code_editor_test.dart）。
    final code = tester.widget<CodeEditor>(find.byType(CodeEditor)).controller;
    code.replace(0, code.text.length, 'export function login(name: string) {}\n');
    await tester.pump();
    expect(find.text('有未保存的修改'), findsOneWidget);
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump();
    expect(find.text('已保存'), findsOneWidget);
    final put = h.api.requests.where((request) => request.$1 == 'PUT').single;
    expect(put.$2, '/sessions/s1/file');
    expect(
      jsonEncode(put.$3),
      jsonEncode({
        'path': 'src/login.ts',
        'content': 'export function login(name: string) {}\n',
        'etag': 'e1',
        'force': false,
      }),
    );
    // M11/X6(2)：移除內嵌編輯器重複「关闭」鈕，透過頂欄「返回预览」退出編輯並回到預覽。
    await tester.tap(find.bySemanticsLabel('返回预览'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump();
    expect(find.text('编辑中'), findsNothing);
    expect(find.text('编辑'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  // 網頁端 Preview.tsx 的 ImageView：圖片載入失敗時整塊換成錯誤的說明（三角形的警告與「图片无法显示，可能是浏览器不支持的
  // 格式。」）。以前 App 留著一個空白的框，什麼都不寫。
  testWidgets('文件：圖片解不出來時寫「图片无法显示…」，不留空白的框', (tester) async {
    Future<http.Response> serve(http.Request request) async =>
        http.Response.bytes(utf8.encode('not a png'), 200, headers: {'content-type': 'image/png'});
    await http.runWithClient(() async {
      await phone(tester);
      final h = _Harness();
      h.view.value = h.view.value.patch(tab: InspectorTab.files, file: const FileTarget.file('broken.png'));
      await tester.pumpWidget(wrap(h.build(), Brightness.light));
      for (var i = 0; i < 20 && find.text(imageFailedText(false)).evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(find.text(imageFailedText(false)), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      expect(imageFailedText(true), '图片无法显示，可能是浏览器不支持的格式。');
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    }, () => MockClient(serve));
  });

  for (final brightness in Brightness.values) {
    testWidgets('文件：Markdown 的預覽，上面那一列寫大小與行數，「查看源码」疊進上面那一列、往右多出 8，照預覽的字級行高（${brightness.name}）', (tester) async {
      // 預覽網址的內容：照 notes.md 回（測試的 binding 讓真的 HttpClient 一律回 400）。
      Future<http.Response> serve(http.Request request) async => http.Response.bytes(
        utf8.encode(notesMarkdown),
        200,
        headers: {'content-type': 'text/markdown; charset=utf-8'},
      );
      double top(Pattern text) => tester.getRect(find.textContaining(text, findRichText: true).first).top;
      await http.runWithClient(() async {
        // 手機（網頁端 402 寬：上面那一列 58 起、44 高，「查看源码」右緣 396、上緣 96；正文從 133.6 起：标题「部署说明」
        // 133.6、段落 162.8、「准备」200.3、清單 226.6 與 252、程式碼區塊 282.5、「链接」331）。
        await phone(tester);
        final h = _Harness();
        h.view.value = h.view.value.patch(tab: InspectorTab.files, file: const FileTarget.file('notes.md'));
        await tester.pumpWidget(wrap(h.build(), brightness));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump();
        expect(find.text('233 B · 14 行'), findsOneWidget);
        final source = tester.getRect(find.ancestor(of: find.text('查看源码'), matching: find.byType(TapTextButton)));
        expect(source.right, moreOrLessEquals(396, epsilon: 0.5));
        expect(source.top, moreOrLessEquals(96, epsilon: 0.5));
        final heading = top('部署说明');
        expect(heading, moreOrLessEquals(133.6, epsilon: 1));
        expect(top('本文件说明') - heading, moreOrLessEquals(162.8 - 133.6, epsilon: 1.5));
        expect(top('准备') - heading, moreOrLessEquals(200.3 - 133.6, epsilon: 1.5));
        expect(top('安装') - heading, moreOrLessEquals(226.6 - 133.6, epsilon: 1.5));
        expect(top('链接') - heading, moreOrLessEquals(331 - 133.6, epsilon: 2.5));
        await expectLater(
          find.byType(Inspector),
          matchesGoldenFile('goldens/inspector_markdown_${brightness.name}.png'),
        );
        await tester.pumpWidget(const SizedBox());
        h.dispose();

        // 電腦（畫面上就是網頁端的 CSS 像素：上面那一列 143 起，「查看源码」右緣比內容多出 8、上緣 181；正文 219 起：
        // 段落 250.5、「准备」290.9、清單 319.3、「链接」428.3）。
        desktopView(tester);
        final d = _Harness();
        d.view.value = d.view.value.patch(tab: InspectorTab.files, file: const FileTarget.file('notes.md'));
        await tester.pumpWidget(d.desktop(brightness));
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();
        final bar = tester.getRect(find.text('233 B · 14 行'));
        final pane = tester.getRect(find.byType(FilePreview));
        final button = tester.getRect(find.ancestor(of: find.text('查看源码'), matching: find.byType(TapTextButton)));
        expect(button.right - (pane.right - 14), moreOrLessEquals(8, epsilon: 0.5));
        expect(button.top - pane.top, moreOrLessEquals(181 - 143, epsilon: 0.5));
        expect(bar.top - pane.top, moreOrLessEquals(156 - 143, epsilon: 1));
        final title = top('部署说明');
        expect(title - pane.top, moreOrLessEquals(219 - 143, epsilon: 1));
        expect(top('本文件说明') - title, moreOrLessEquals(250.5 - 219, epsilon: 1.5));
        expect(top('准备') - title, moreOrLessEquals(290.9 - 219, epsilon: 1.5));
        expect(top('安装') - title, moreOrLessEquals(319.3 - 219, epsilon: 1.5));
        // 程式碼區塊的字照網頁端 `.md pre`（`--chat-text` 預設的 14 乘 0.84，固定的 px），內距 10 12 乘 desktopPx（
        // 以前照正文的字級、區塊後面多 2.5）。
        expect(top('链接') - title, moreOrLessEquals(428.3 - 219, epsilon: 1));
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('goldens/inspector_markdown_desktop_${brightness.name}.png'),
        );
        await tester.pumpWidget(const SizedBox());
        d.dispose();
      }, () => MockClient(serve));
    });
  }

  testWidgets('電腦：滑過沒寫名稱的分頁，下面浮出名稱；右側欄的終端字號小兩號', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final h = _Harness();
    await tester.pumpWidget(
      desktopWrap(
        Builder(
          builder: (context) => Align(
            alignment: Alignment.centerRight,
            child: InspectorPanel(
              data: InspectorData(
                space: h.space,
                session: session,
                onMissing: h.missing.add,
                feed: Fixed(events),
                available: true,
                git: h.git,
                prefs: h.prefs,
              ),
              view: h.view,
              room: 1008,
              floating: false,
              onClose: () {},
            ),
          ),
        ),
        Brightness.light,
      ),
    );
    await tester.pump(const Duration(milliseconds: 250));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    // 「改动」選中、寫著名稱；滑過「Git」浮出名稱。
    expect(find.text('Git'), findsNothing);
    await mouse.moveTo(tester.getCenter(find.bySemanticsLabel('Git')));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Git'), findsOneWidget);
    final tip = tester.getRect(find.text('Git'));
    expect(tip.top, greaterThan(tester.getRect(find.bySemanticsLabel('Git')).bottom + 8));
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    expect(find.text('Git'), findsNothing);
    // 終端分頁：設定的字號 13（滑鼠的預設）小兩號。
    h.prefs.terminalFontSizeValue = 13;
    h.view.value = h.view.value.patch(tab: InspectorTab.terminal);
    await tester.pump(const Duration(milliseconds: 100));
    expect(tester.widget<ShellsPanel>(find.byType(ShellsPanel)).fontSize, 11);
    await tester.pumpWidget(const SizedBox());
    h.dispose();
  });

  group('PR 与 CI', () {
    const pr = {
      'available': true,
      'branch': 'feature',
      'base': 'main',
      'pr': {
        'number': 12,
        'title': '修好登录',
        'url': 'https://github.com/a/b/pull/12',
        'state': 'open',
        'draft': false,
        'review': 'approved',
        'checks': [
          {'name': 'test', 'state': 'pass'},
          {'name': 'lint', 'state': 'fail', 'url': 'https://github.com/a/b/actions/1'},
          {'name': 'build', 'state': 'pending'},
        ],
      },
      'checks': <Object>[],
    };

    testWidgets('Git 頂部：PR 的編號、狀態、審查與 CI，點合計展開每一項；交付卡上也寫著，「在 Git 里看」換到 Git', (tester) async {
      await phone(tester);
      final h = _Harness(resultEvents);
      h.api.pull = pr;
      h.view.value = h.view.value.patch(tab: InspectorTab.git);
      await tester.pumpWidget(wrap(h.build(), Brightness.light));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(find.bySemanticsLabel('#12 修好登录'), findsOneWidget);
      expect(find.text('打开中'), findsOneWidget);
      expect(find.text('已批准'), findsOneWidget);
      expect(find.text('CI 1 通过 · 1 失败 · 1 进行中'), findsOneWidget);
      expect(find.text('lint'), findsNothing);
      await tester.tap(find.text('CI 1 通过 · 1 失败 · 1 进行中'));
      await tester.pump();
      expect(find.text('lint'), findsOneWidget);
      // 點 PR 交給系統打開（網頁端是新分頁）。
      final opened = <Uri>[];
      final original = urlLauncher;
      addTearDown(() => urlLauncher = original);
      urlLauncher = (uri) async {
        opened.add(uri);
        return true;
      };
      await tester.tap(find.bySemanticsLabel('#12 修好登录'));
      expect(opened, [Uri.parse('https://github.com/a/b/pull/12')]);
      expect(h.missing, isEmpty);
      h.view.value = h.view.value.patch(tab: InspectorTab.result);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('PR 与 CI'), findsOneWidget);
      await tester.tap(find.text('在 Git 里看'));
      await tester.pump();
      expect(h.view.value.tab, InspectorTab.git);
      await tester.pumpWidget(const SizedBox());
      h.dispose();
    });

    testWidgets('功能分支還沒有 PR：「建立 PR…」寫標題與說明，送出', (tester) async {
      await phone(tester);
      final h = _Harness(resultEvents);
      h.api.pull = {'available': true, 'branch': 'feature', 'base': 'main', 'checks': <Object>[]};
      h.view.value = h.view.value.patch(tab: InspectorTab.git);
      await tester.pumpWidget(wrap(h.build(), Brightness.light));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(find.text('feature 还没有 PR', findRichText: true), findsOneWidget);
      await tester.tap(find.text('建立 PR…'));
      await tester.pump();
      expect(find.text('把 feature 合进 main（先推送）', findRichText: true), findsOneWidget);
      await tester.enterText(find.byType(EditableText).at(1), '顺便修好了提示');
      await tester.tap(find.text('先建成草稿'));
      await tester.pump();
      await tester.tap(find.text('建立 PR'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final post = h.api.requests.where((request) => request.$1 == 'POST' && request.$2.endsWith('/git/pr')).single;
      expect(jsonEncode(post.$3), jsonEncode({'title': 'feature', 'body': '顺便修好了提示', 'draft': true}));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 5));
      h.dispose();
    });
  });

  testWidgets('A2：文件面板「搜索文件」搜尋框在實際點擊與無障礙語意點擊時均能聚焦', (tester) async {
    final handle = tester.ensureSemantics();
    try {
      final h = await desk(tester, InspectorTab.files);
      EditableText fileSearch() => tester.widget<EditableText>(find.byType(EditableText));
      expect(fileSearch().focusNode.hasFocus, isFalse);
      // 確認檔案面板僅有單一「搜索文件」文字欄位語意節點，無外層重複節點。
      expect(find.semantics.byLabel('搜索文件'), findsOne);
      expect(find.semantics.byFlag(SemanticsFlag.isTextField), findsOne);
      expect(tester.getSemantics(find.byType(EditableText)).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

      await tester.tap(find.bySemanticsLabel('搜索文件'));
      await tester.pump();
      expect(fileSearch().focusNode.hasFocus, isTrue);

      fileSearch().focusNode.unfocus();
      await tester.pump();
      expect(fileSearch().focusNode.hasFocus, isFalse);

      tester.semantics.tap(find.semantics.byLabel('搜索文件'));
      await tester.pump();
      expect(fileSearch().focusNode.hasFocus, isTrue);

      await tester.pumpWidget(const SizedBox());
      h.dispose();
    } finally {
      handle.dispose();
    }
  });
}
