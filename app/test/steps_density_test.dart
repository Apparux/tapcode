// 對話模式手機步驟列密度回歸測試：
// - 觸控時工具步驟列、命令群組標題列、群組內命令列與步驟內思考列最小高 26px，步驟群組標題列 28px；
// - 「预览」「标注」按鈕視覺高 26px 不撐高整列，並透過外擴熱區於卡片上下邊緣維持 36px 觸控高度且不搶相鄰列點擊；
// - 相鄰步驟列之間零空隙、逐點準確展開對應列；電腦端高度與間距完全不變。
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/subagents.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart';
import 'package:tap_code/state/transcript_feed.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/markdown.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'conversation_test.dart' show Fixed;
import 'login_test.dart' show wrap;

final _baseAt = DateTime(2026, 12, 18, 10, 0).millisecondsSinceEpoch;

class _CustomTimelineSource extends ChangeNotifier implements TranscriptSource {
  _CustomTimelineSource(this.timeline, List<TranscriptEvent> rawEvents) : events = EventLog.of(rawEvents);

  @override
  final Timeline timeline;
  @override
  final EventLog events;
  @override
  bool get loaded => true;
  @override
  String? get reason => null;
  @override
  bool get more => false;
  @override
  bool get older => false;
  @override
  Future<void> loadOlder() async {}
  @override
  Future<Uint8List> image(ChatImageRef ref, {bool thumb = true}) => Future.error(StateError('沒有圖'));
  @override
  List<Subagent> get subagents => const [];
}

List<TranscriptEvent> _densityEvents({bool live = true}) => [
  UserEvent(uuid: 'u1', at: _baseAt, text: '检查构建并验证预览'),
  ToolEvent(uuid: 't1', at: _baseAt + 1000, cwd: '/work/demo', id: 'read1', name: 'Read', summary: 'README.md'),
  ResultEvent(uuid: 'r1', at: _baseAt + 1500, id: 'read1', ok: true, text: 'README_CONTENT_ALPHA'),
  ToolEvent(uuid: 't2', at: _baseAt + 2000, cwd: '/work/demo', id: 'read2', name: 'Read', summary: 'src/app.ts'),
  ResultEvent(uuid: 'r2', at: _baseAt + 2500, id: 'read2', ok: true, text: 'APP_TS_CONTENT_BETA'),
  ToolEvent(uuid: 't3', at: _baseAt + 3000, cwd: '/work/demo', id: 'write1', name: 'Write', summary: 'preview.html'),
  ResultEvent(uuid: 'r3', at: _baseAt + 3500, id: 'write1', ok: true, text: 'WROTE_PREVIEW_HTML'),
  ToolEvent(
    uuid: 't4',
    at: _baseAt + 4000,
    cwd: '/work/demo',
    id: 'cmd1',
    name: 'Bash',
    summary: 'git status -sb',
    description: '检查工作树状态',
  ),
  ResultEvent(uuid: 'r4', at: _baseAt + 4500, id: 'cmd1', ok: true, text: '## main'),
  ToolEvent(
    uuid: 't5',
    at: _baseAt + 5000,
    cwd: '/work/demo',
    id: 'cmd2',
    name: 'Bash',
    summary: 'npm test',
    description: '运行单元测试',
  ),
  if (!live) ResultEvent(uuid: 'r5', at: _baseAt + 5500, id: 'cmd2', ok: true, text: '12 passing'),
  if (!live) AssistantEvent(uuid: 'a1', at: _baseAt + 6000, text: '全部检查完成。', model: 'claude-opus-5-5'),
  if (!live) TurnEvent(at: _baseAt + 6500, ms: 6500),
];

Widget _buildConversation(
  TranscriptSource source, {
  required bool desktop,
  bool live = true,
  void Function(String path, String? uuid, String? cwd)? onPreview,
  void Function(String path, String? uuid, String? cwd)? onAnnotate,
}) => wrap(
  Builder(
    builder: (context) => UiScale(
      touch: !desktop,
      child: ColoredBox(
        color: TapTheme.colorsOf(context).bg,
        child: StepFiles(
          onPreview: onPreview,
          onAnnotate: onAnnotate,
          child: Conversation(feed: source, agent: 'claude', live: live, onMissing: (_) {}),
        ),
      ),
    ),
  ),
  Brightness.light,
);

void main() {
  testWidgets('手機觸控：步驟列 26px、標題列 28px、命令群組 26px，相鄰點擊精準且按鈕外擴不搶列', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final previewed = <String>[];
    final annotated = <String>[];
    await tester.pumpWidget(
      _buildConversation(
        Fixed(_densityEvents(live: true)),
        desktop: false,
        live: true,
        onPreview: (p, _, _) => previewed.add(p),
        onAnnotate: (p, _, _) => annotated.add(p),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    final headFinder = find.bySemanticsLabel(RegExp(r'步骤：读 2、改 1、运行 2'));
    expect(headFinder, findsOneWidget);
    if (find.text('正在执行 2 条命令').evaluate().isEmpty) {
      await tester.tap(headFinder);
      await tester.pump(const Duration(milliseconds: 200));
    }

    final headRect = tester.getRect(headFinder);
    expect(headRect.height, closeTo(28.0, 0.5));

    final read1Finder = find.bySemanticsLabel(RegExp(r'^读取\nREADME\.md'));
    final read2Finder = find.bySemanticsLabel(RegExp(r'^读取\nsrc/app\.ts'));
    final writeFinder = find.bySemanticsLabel(RegExp(r'^写入\npreview\.html'));
    final cmdHeadFinder = find.bySemanticsLabel(RegExp(r'^正在执行 2 条命令'));
    final cmd1Finder = find.bySemanticsLabel(RegExp(r'^运行\n检查工作树状态'));
    final cmd2Finder = find.bySemanticsLabel(RegExp(r'^运行\n运行单元测试'));

    final read1Rect = tester.getRect(read1Finder);
    final read2Rect = tester.getRect(read2Finder);
    final writeRect = tester.getRect(writeFinder);
    final cmdHeadRect = tester.getRect(cmdHeadFinder);
    final cmd1Rect = tester.getRect(cmd1Finder);
    final cmd2Rect = tester.getRect(cmd2Finder);

    expect(read1Rect.height, closeTo(26.0, 0.5));
    expect(read2Rect.height, closeTo(26.0, 0.5));
    expect(writeRect.height, closeTo(26.0, 0.5));
    expect(cmdHeadRect.height, closeTo(26.0, 0.5));
    expect(cmd1Rect.height, closeTo(26.0, 0.5));
    expect(cmd2Rect.height, closeTo(26.0, 0.5));

    // 相鄰步驟列之間零空隙
    expect(read2Rect.top, closeTo(read1Rect.bottom, 0.1));
    expect(writeRect.top, closeTo(read2Rect.bottom, 0.1));
    expect(cmd2Rect.top, closeTo(cmd1Rect.bottom, 0.1));

    // 第一列右側「预览 README.md」視覺高 26px，在列上方 3px（卡片上內距）處可透過 TouchHitPad 36px 熱區命中
    final preview1Finder = find.bySemanticsLabel('预览 README.md');
    final preview1Rect = tester.getRect(preview1Finder);
    expect(preview1Rect.height, closeTo(26.0, 0.5));
    await tester.tapAt(Offset(preview1Rect.center.dx, preview1Rect.top - 3));
    await tester.pump(const Duration(milliseconds: 100));
    expect(previewed, ['README.md']);

    // 在「预览 README.md」正下方 2px（已落入相鄰第二列）點擊，必須命中第二列而非誤觸第一列预览
    await tester.tapAt(Offset(read2Rect.left + 40, read2Rect.top + 2));
    await tester.pump(const Duration(milliseconds: 200));
    expect(previewed, ['README.md']);
    expect(find.textContaining('APP_TS_CONTENT_BETA'), findsOneWidget);
    expect(find.textContaining('README_CONTENT_ALPHA'), findsNothing);

    // 收起第二列後，點擊第一列底部邊緣（bottom - 1），確認只展開第一列
    await tester.tapAt(Offset(read2Rect.left + 40, read2Rect.center.dy));
    await tester.pump(const Duration(milliseconds: 200));

    final r1 = tester.getRect(read1Finder);
    await tester.tapAt(Offset(r1.left + 40, r1.bottom - 1));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.textContaining('README_CONTENT_ALPHA'), findsOneWidget);
    expect(find.textContaining('APP_TS_CONTENT_BETA'), findsNothing);

    // 點擊「标注 preview.html」有反應
    await tester.tap(find.bySemanticsLabel('标注 preview.html'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(annotated, ['preview.html']);
  });

  testWidgets('手機觸控：步驟內思考列（_ThinkingRow）最小高 26px 且與相鄰步驟零空隙', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final timeline = Timeline(
      tasks: const [],
      items: [
        UserItem(key: 'u1', uuid: 'u1', at: _baseAt, text: '检查'),
        StepsItem(
          key: 's1',
          at: _baseAt + 500,
          steps: [
            ThinkingStep(key: 'th1', at: _baseAt + 600, text: '先检查配置文件再修改源码。', ms: 1200),
            ToolStep(
              key: 'tl1',
              at: _baseAt + 1000,
              id: 'read1',
              name: 'Read',
              summary: 'README.md',
              result: ResultEvent(uuid: 'r1', at: _baseAt + 1200, id: 'read1', ok: true, text: 'README_TEXT'),
            ),
          ],
        ),
      ],
    );
    await tester.pumpWidget(
      _buildConversation(
        _CustomTimelineSource(timeline, [UserEvent(uuid: 'u1', at: _baseAt, text: '检查')]),
        desktop: false,
        live: true,
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    final headFinder = find.bySemanticsLabel(RegExp(r'步骤：读 1'));
    expect(headFinder, findsOneWidget);
    if (find.bySemanticsLabel(RegExp(r'^思考：')).evaluate().isEmpty) {
      await tester.tap(headFinder);
      await tester.pump(const Duration(milliseconds: 200));
    }

    final thinkFinder = find.bySemanticsLabel(RegExp(r'^思考：'));
    final readFinder = find.bySemanticsLabel(RegExp(r'^读取\nREADME\.md'));
    expect(thinkFinder, findsOneWidget);
    expect(readFinder, findsOneWidget);

    final thinkRect = tester.getRect(thinkFinder);
    final readRect = tester.getRect(readFinder);
    expect(thinkRect.height, closeTo(26.0, 0.5));
    expect(readRect.height, closeTo(26.0, 0.5));
    expect(readRect.top, closeTo(thinkRect.bottom, 0.1));

    expect(find.byType(MarkdownView), findsNothing);
    await tester.tap(thinkFinder);
    await tester.pump(const Duration(milliseconds: 200));
    expect(
      find.descendant(of: find.byType(MarkdownView), matching: find.textContaining('先检查配置文件再修改源码', findRichText: true)),
      findsOneWidget,
    );
  });

  testWidgets('電腦版（非觸控）：步驟列、標題列與間距維持原尺寸不變', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      _buildConversation(
        Fixed(_densityEvents(live: true)),
        desktop: true,
        live: true,
        onPreview: (_, _, _) {},
        onAnnotate: (_, _, _) {},
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));

    final headFinder = find.bySemanticsLabel(RegExp(r'步骤：读 2、改 1、运行 2'));
    expect(headFinder, findsOneWidget);
    // 電腦端在 UiScale(touch: false) 縮放（14/13）下，22*13/14 維持原 22px、按鈕 24*13/14 維持原 24px（遠小於觸控 28/26）
    expect(tester.getRect(headFinder).height, closeTo(22.0, 1.0));

    if (find.text('正在执行 2 条命令').evaluate().isEmpty) {
      await tester.tap(headFinder);
      await tester.pump(const Duration(milliseconds: 200));
    }

    final read1Rect = tester.getRect(find.bySemanticsLabel(RegExp(r'^读取\nREADME\.md')));
    final read2Rect = tester.getRect(find.bySemanticsLabel(RegExp(r'^读取\nsrc/app\.ts')));
    final cmdHeadRect = tester.getRect(find.bySemanticsLabel(RegExp(r'^正在执行 2 条命令')));
    final previewRect = tester.getRect(find.bySemanticsLabel('预览 README.md'));

    expect(read1Rect.height, closeTo(22.0, 1.0));
    expect(cmdHeadRect.height, closeTo(22.0, 1.0));
    expect(previewRect.height, closeTo(24.0, 1.0));
    // 電腦版保留 spacing: 1（乘以桌面縮放約 1.08px）
    expect(read2Rect.top - previewRect.bottom, greaterThan(0.5));
  });
}
