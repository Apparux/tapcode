import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team_timeline.dart';
import 'package:tap_code/pages/team/team_weave.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/weave/loom.dart';
import 'package:tap_code/ui/weave/rope.dart';
import 'package:tap_code/ui/weave/yarn_cloth.dart';

import 'weave_sample.dart';

const _m = 60000;
const _now = weaveSampleNow;

/// 把示範團隊寫成接口的樣子：整頁從快照開始走一遍。
TimelineSnapshot _snapshot({bool waiting = true}) {
  final input = weaveSampleInput();
  return TimelineSnapshot.fromJson({
    'schema': 1,
    'teamId': 'demo',
    'asOf': _now,
    'revision': 1,
    'lastSeq': 1,
    'digest': 'demo-$waiting',
    'from': _now - 24 * 60 * _m,
    'to': _now,
    'members': [
      {'sessionId': 'lead', 'name': '统筹', 'role': 'leader', 'agent': 'claude'},
      for (final m in input.members)
        {'sessionId': m.id, 'name': m.name, 'role': 'member', 'agent': m.agent, 'colorIndex': m.colorIndex},
    ],
    'segments': [
      for (final t in input.tasks)
        for (final (i, (start, end)) in t.rounds.indexed)
          {
            'id': '${t.key}-$i',
            'sessionId': t.memberId,
            'taskId': t.key,
            'taskCode': t.code,
            'title': t.title,
            'start': start,
            if (!t.open) 'end': end,
            'open': t.open,
            'taskStatus': t.open ? 'running' : 'done',
          },
    ],
    'links': [
      for (final (i, d) in input.dispatches.indexed)
        {
          'seq': i,
          'kind': 'dispatch',
          'from': 'lead',
          'to': d.memberId,
          'at': d.at,
          'taskCode': d.code,
          'text': '按设计稿实现，完成后附上截图。',
        },
      for (final (i, at) in input.words.indexed)
        {'seq': 100 + i, 'kind': 'user', 'from': '', 'to': 'lead', 'at': at, 'text': ''},
    ],
    'waits': [
      if (waiting)
        {
          'id': 'w1',
          'kind': 'question',
          'sessionId': 'c',
          'start': _now - 4 * _m,
          'open': true,
          'summary': '搜索结果每页显示多少条？',
        },
    ],
    'verifies': [
      for (final (i, at) in input.passes.indexed)
        {'id': 'p$i', 'name': '自动测试', 'status': 'passed', 'start': at - _m, 'end': at},
      for (final f in input.failures) {'id': f.id, 'name': f.name, 'status': 'failed', 'start': f.at - _m, 'end': f.at},
    ],
    'marks': [
      for (final (i, b) in input.merges.indexed) {'kind': 'batchMerged', 'ref': 'B$i', 'title': b.title, 'at': b.at},
    ],
  });
}

class _Page extends StatefulWidget {
  const _Page({required this.dark, required this.wide, this.waiting = true, this.opened});

  final bool dark;
  final bool wide;
  final bool waiting;
  final ValueChanged<String>? opened;

  @override
  State<_Page> createState() => _PageState();
}

class _PageState extends State<_Page> {
  String? member, expanded;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    padding: const EdgeInsets.all(16),
    child: TeamWeaveView(
      snapshot: _snapshot(waiting: widget.waiting),
      nowMs: _now,
      tzOffsetMinutes: 480,
      wide: widget.wide,
      memberId: member,
      onMember: (id) => setState(() => member = id),
      expandedId: expanded,
      onExpand: (id) => setState(() => expanded = expanded == id ? null : id),
      onOpenWait: (wait) => widget.opened?.call(wait.id),
      detail: (context, run) => SizedBox(height: 96, child: Text('过程：${run.displayTitle}')),
      fallback: (context) => const Text('一般清单'),
    ),
  );
}

void main() {
  final key = GlobalKey();

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 4; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 120)));
      await tester.pump(const Duration(milliseconds: 160));
    }
  }

  Future<void> show(WidgetTester tester, Widget page, {required Size size, required bool dark}) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = size * 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      WidgetsApp(
        color: const Color(0xFFFFFFFF),
        debugShowCheckedModeBanner: false,
        pageRouteBuilder: <T>(settings, builder) =>
            PageRouteBuilder<T>(settings: settings, pageBuilder: (context, _, _) => builder(context)),
        home: TapThemeScope(
          brightness: dark ? Brightness.dark : Brightness.light,
          child: Builder(
            builder: (context) => RepaintBoundary(
              key: key,
              child: ColoredBox(color: TapTheme.colorsOf(context).sessionBg, child: page),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> shot(WidgetTester tester, String name) async {
    final dir = Platform.environment['WEAVE_SHOTS'];
    if (dir == null) return;
    await tester.runAsync(() async {
      final box = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await box.toImage(pixelRatio: 2);
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      File('$dir/$name.png').writeAsBytesSync(data!.buffer.asUint8List());
      image.dispose();
    });
  }

  for (final (name, size, wide, dark) in [
    ('page-desktop-light', const Size(1000, 1300), true, false),
    ('page-desktop-dark', const Size(1000, 1300), true, true),
    ('page-phone-light', const Size(390, 1300), false, false),
    ('page-phone-dark', const Size(390, 1300), false, true),
  ]) {
    testWidgets('整頁：$name', (tester) async {
      await show(
        tester,
        _Page(dark: dark, wide: wide),
        size: size,
        dark: dark,
      );
      expect(find.byType(YarnCloth), findsOneWidget);
      expect(find.byType(WeaveLoom), findsOneWidget);
      expect(find.byType(WeaveRope), findsOneWidget);
      expect(find.text('正在进行 2 项'), findsOneWidget);
      expect(find.text('搜索结果每页显示多少条？'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await shot(tester, name);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('點一列：布在原處展開，下面的往下移；再點一次收回', (tester) async {
    await show(tester, const _Page(dark: false, wide: true, waiting: false), size: const Size(1000, 1300), dark: false);
    final below = find.text('更新安装说明');
    final before = tester.getTopLeft(below).dy;
    await tester.tap(find.text('购物车改为分步填写'));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('过程：购物车改为分步填写'), findsOneWidget);
    expect(tester.getTopLeft(below).dy, greaterThan(before + 90));
    await shot(tester, 'page-expanded');
    await tester.tap(find.text('购物车改为分步填写'));
    await settle(tester);
    await tester.pump(const Duration(milliseconds: 400));
    await settle(tester);
    expect(tester.getTopLeft(below).dy, closeTo(before, 1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('點上方的成員只看他的部分，再點一次還原', (tester) async {
    await show(tester, const _Page(dark: false, wide: true, waiting: false), size: const Size(1000, 1300), dark: false);
    await tester.tap(find.bySemanticsLabel('只看 前端开发'));
    await settle(tester);
    expect(find.bySemanticsLabel('显示所有成员'), findsOneWidget);
    await shot(tester, 'page-member');
    await tester.tap(find.bySemanticsLabel('显示所有成员'));
    await settle(tester);
    expect(find.bySemanticsLabel('只看 前端开发'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('「展开布面」把布放大到整頁寬，文字讓開', (tester) async {
    await show(tester, const _Page(dark: false, wide: true, waiting: false), size: const Size(1000, 1300), dark: false);
    final narrow = tester.getSize(find.byType(YarnCloth)).width;
    await tester.tap(find.text('展开布面'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await settle(tester);
    expect(tester.getSize(find.byType(YarnCloth)).width, greaterThan(narrow * 1.8));
    await shot(tester, 'page-zoomed');
    await tester.tap(find.text('收起布面'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(tester.getSize(find.byType(YarnCloth)).width, closeTo(narrow, 1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('按「去处理」與拉線頭都打開同一件事', (tester) async {
    final opened = <String>[];
    await show(tester, _Page(dark: false, wide: true, opened: opened.add), size: const Size(1000, 1300), dark: false);
    await tester.tap(find.text('去处理'));
    expect(opened, ['w1']);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('重播：從空的織機織起，照當時的紀錄顯示；走完或按停止都回到現在', (tester) async {
    await show(tester, const _Page(dark: false, wide: true), size: const Size(1000, 1300), dark: false);
    final head = tester.getTopLeft(find.byType(YarnCloth)).dy, bottom = tester.getBottomLeft(find.byType(YarnCloth)).dy;
    final page = tester.state<ScrollableState>(find.byType(Scrollable)).position.maxScrollExtent;
    await tester.tap(find.text('重播'));
    await tester.pump();
    expect(find.text('停止重播'), findsOneWidget);
    expect(find.text('正在进行 2 项'), findsNothing);
    expect(find.byType(WeaveRope), findsNothing);
    // 一開始整塊布都還在織口上方
    expect(tester.getBottomLeft(find.byType(YarnCloth)).dy, closeTo(head, 2));
    await tester.pump(const Duration(seconds: 6));
    await settle(tester);
    final now = tester.getBottomLeft(find.byType(YarnCloth)).dy;
    expect(now, inExclusiveRange(head + 100, bottom - 50));
    expect(tester.state<ScrollableState>(find.byType(Scrollable)).position.maxScrollExtent, page);
    await shot(tester, 'page-replay');
    await tester.tap(find.text('停止重播'));
    await tester.pump();
    expect(find.text('正在进行 2 项'), findsOneWidget);
    expect(tester.getBottomLeft(find.byType(YarnCloth)).dy, closeTo(bottom, 1));
    await tester.tap(find.text('重播'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 41));
    await tester.pump();
    expect(find.text('重播'), findsOneWidget);
    expect(find.byType(WeaveRope), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
