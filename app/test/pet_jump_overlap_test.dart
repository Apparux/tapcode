// 手機上「回到最新」按鈕與像素寵物重疊回歸測試：
// 覆蓋空閒、工作中（含 WorkDock 與子代理小幫手）、只剩後台命令、統籌頁兩分頁（含最長跨分頁膠囊與團隊工作膠囊），
// 以及一般 CLI 與 1.5 倍寬高的 agy 寵物；並對照電腦版 1280×860 維持原位不變。
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/api/models.dart' show BackgroundTask;
import 'package:tap_code/logic/pet.dart';
import 'package:tap_code/logic/team_pill.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/pages/session/conversation.dart' show Conversation, LivePill;
import 'package:tap_code/pages/team/team_pill.dart' show TeamPill;
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/jump_button.dart';
import 'package:tap_code/ui/pet.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'conversation_test.dart' show Fixed;
import 'login_test.dart' show wrap;
import 'test_now.dart' show testNow;

List<TranscriptEvent> _longEvents({bool working = false, bool withWorkDock = false}) {
  final list = <TranscriptEvent>[];
  final now = testNow;
  for (var i = 1; i <= 14; i++) {
    final t = now - (16 - i) * 60000;
    list.add(UserEvent(uuid: 'u$i', at: t, text: '第 $i 轮提问：请检查布局与滚动表现'));
    list.add(
      AssistantEvent(
        uuid: 'a$i',
        at: t + 800,
        text: '第 $i 轮回复：\n${List.filled(4, '这是一段较长的说明文字，确保列表高度足以触发向上翻阅与回到最新按钮。').join('\n')}',
        model: 'claude-opus-5-5',
      ),
    );
    list.add(TurnEvent(at: t + 1000, ms: 900, cost: 0.004));
  }
  if (working) {
    list.add(StatusEvent(CliStatus(model: 'claude-opus-5-5')));
    list.add(UserEvent(uuid: 'u-live', at: now - 12000, text: '继续处理当前任务'));
    if (withWorkDock) {
      // 工作小卡只列任務清單：正在執行的動作在對話最後那一行。
      list.add(
        TasksEvent(
          at: now - 11800,
          items: [
            Task(id: '1', subject: '检查布局', status: 'completed'),
            Task(id: '2', subject: '运行宠物布局测试', status: 'in_progress'),
          ],
        ),
      );
      list.add(
        ToolEvent(
          uuid: 't-live',
          at: now - 11500,
          id: 'tool-live',
          name: 'Bash',
          summary: 'flutter test test/pet_test.dart',
          description: '运行宠物布局测试',
        ),
      );
    }
  }
  return list;
}

class _Harness {
  final link = LayerLink();
  final host = GlobalKey();
  final draft = TextEditingController();
  final stage = PetStage();
  final livePillKey = GlobalKey();

  Widget build({
    required Fixed feed,
    String agent = 'claude',
    bool live = false,
    bool compacting = false,
    ({int? agents, int? workflows})? waiting,
    String? liveElsewhereLabel,
    List<BackgroundTask>? shells,
    Widget Function(double maxWidth)? teamPill,
    bool hasWorkDock = false,
    List<String> crew = const [],
    bool reduce = false,
    bool mobile = true,
  }) {
    final mood = live
        ? PetMood.working
        : (shells != null || teamPill != null)
        ? PetMood.background
        : PetMood.idle;
    final perchDock = hasWorkDock && live;
    return wrap(
      Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: reduce),
          child: Stack(
            children: [
              Column(
                children: [
                  Expanded(
                    child: Conversation(
                      feed: feed,
                      agent: agent,
                      live: live,
                      running: true,
                      compacting: compacting,
                      waiting: waiting,
                      liveElsewhereLabel: liveElsewhereLabel,
                      livePillKey: livePillKey,
                      shells: shells,
                      teamPill: teamPill,
                      workDockPet: perchDock ? link : null,
                      petStage: stage,
                      onMissing: (_) {},
                      search: false,
                    ),
                  ),
                  Padding(
                    padding: EdgeInsets.fromLTRB(mobile ? 6 : 16, mobile ? 6 : 0, mobile ? 6 : 16, 6),
                    child: Center(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: mobile ? double.infinity : 760 * desktopPx),
                        child: Stack(
                          key: host,
                          children: [
                            const SizedBox(height: 84, width: double.infinity),
                            if (!perchDock)
                              Positioned(
                                top: 0,
                                right: 0,
                                child: CompositedTransformTarget(link: link, child: const SizedBox.shrink()),
                              ),
                          ],
                        ),
                      ),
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
                  agent: agent,
                  mood: mood,
                  stage: stage,
                  draft: draft,
                  crew: crew,
                  sink: perchDock ? 1 : 2,
                ),
              ),
            ],
          ),
        ),
      ),
      Brightness.light,
    );
  }

  void dispose() {
    draft.dispose();
    stage.dispose();
  }
}

void _setViewport(WidgetTester tester, {required bool mobile, double? width}) {
  tester.view.physicalSize = mobile ? Size(width ?? 390, 844) : const Size(1280, 860);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

List<Rect> _petRects(WidgetTester tester) => find
    .descendant(of: find.byType(Pet), matching: find.byType(MascotView))
    .evaluate()
    .map((e) => tester.getRect(find.byWidget(e.widget)))
    .toList();

Rect _jumpRect(WidgetTester tester) => tester.getRect(find.byType(JumpButton));

Future<void> _scrollUp(WidgetTester tester) async {
  // 對話清單為 reverse: true，向下拖動即向上翻閱歷史訊息。
  await tester.drag(find.byType(Scrollable).first, const Offset(0, 320));
  await tester.pump();
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

void _expectNoOverlap(WidgetTester tester, {Finder? pill}) {
  final jump = _jumpRect(tester);
  final jumpWidget = tester.widget<JumpButton>(find.byType(JumpButton));
  expect(jumpWidget.shown, isTrue, reason: '「回到最新」按鈕應為顯示狀態');
  final pets = _petRects(tester);
  expect(pets, isNotEmpty, reason: '畫面上應有像素寵物');
  for (final rect in pets) {
    expect(rect.overlaps(jump), isFalse, reason: '像素寵物 $rect 與「回到最新」按鈕 $jump 不得重疊');
  }
  if (pill != null && pill.evaluate().isNotEmpty) {
    final pillRect = tester.getRect(pill.first);
    expect(pillRect.overlaps(jump), isFalse, reason: '膠囊 $pillRect 與「回到最新」按鈕 $jump 不得重疊');
  }
}

Future<void> _expectBothTappable(WidgetTester tester) async {
  // 先點擊寵物確認會跳起且未誤觸「回到最新」。
  final mainPet = find.descendant(of: find.byType(Pet), matching: find.byType(MascotView)).first;
  final beforeTop = tester.getRect(mainPet).top;
  await tester.tapAt(tester.getRect(mainPet).center);
  await tester.pump(const Duration(milliseconds: 140));
  expect(tester.getRect(mainPet).top, lessThan(beforeTop - 2), reason: '點擊像素寵物應可觸發跳躍');
  expect(tester.widget<JumpButton>(find.byType(JumpButton)).shown, isTrue, reason: '點擊寵物不應誤觸回到最新');
  await tester.pump(const Duration(milliseconds: 350));

  // 再點擊「回到最新」按鈕確認確實捲回底部並收起按鈕。
  await tester.tapAt(_jumpRect(tester).center);
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(tester.widget<JumpButton>(find.byType(JumpButton)).shown, isFalse, reason: '點擊「回到最新」應回到最新並隱藏按鈕');
}

void main() {
  // 固定像素寵物亂數種子，避免隨機觸發伸懶腰時上移高度掩蓋點擊跳躍高度差造成偶發失敗。
  setUp(() => Pet.debugRandom = () => math.Random(1));
  tearDown(() => Pet.debugRandom = null);

  for (final agent in ['claude', 'agy']) {
    testWidgets('手機空閒往上翻閱：寵物讓出「回到最新」且兩者皆可點擊（$agent）', (tester) async {
      await withClock(tester.binding.clock, () async {
        _setViewport(tester, mobile: true);
        final h = _Harness();
        addTearDown(h.dispose);
        await tester.pumpWidget(h.build(feed: Fixed(_longEvents()), agent: agent));
        await tester.pump(const Duration(milliseconds: 100));

        await _scrollUp(tester);
        // 觀察走路期間多步均不得重疊。
        for (var i = 0; i < 12; i++) {
          _expectNoOverlap(tester);
          await tester.pump(const Duration(milliseconds: 220));
        }
        await _expectBothTappable(tester);
        await tester.pumpWidget(const SizedBox());
      });
    });
  }

  testWidgets('手機空閒往上翻閱（減少動態效果）：寵物仍讓出「回到最新」', (tester) async {
    _setViewport(tester, mobile: true);
    final h = _Harness();
    addTearDown(h.dispose);
    await tester.pumpWidget(h.build(feed: Fixed(_longEvents()), agent: 'agy', reduce: true));
    await tester.pump();

    await _scrollUp(tester);
    _expectNoOverlap(tester);
    await tester.pumpWidget(const SizedBox());
  });

  for (final agent in ['claude', 'agy']) {
    testWidgets('手機工作中往上翻閱（含 WorkDock 與子代理小幫手）：主寵物、小幫手與膠囊皆不重疊按鈕（$agent）', (tester) async {
      await withClock(tester.binding.clock, () async {
        _setViewport(tester, mobile: true);
        final h = _Harness();
        addTearDown(h.dispose);
        await tester.pumpWidget(
          h.build(
            feed: Fixed(_longEvents(working: true, withWorkDock: true)),
            agent: agent,
            live: true,
            hasWorkDock: true,
            crew: const ['sub-1', 'sub-2', 'sub-3'],
          ),
        );
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 160));
        }

        await _scrollUp(tester);
        for (var i = 0; i < 15; i++) {
          _expectNoOverlap(tester, pill: find.byType(LivePill));
          await tester.pump(const Duration(milliseconds: 160));
        }
        // 手機版「回到最新」上移至膠囊與寵物上方後，主寵物穩定留在膠囊右側，不跳往左側。
        final workPillRect = tester.getRect(find.byType(LivePill));
        final workMainPet = _petRects(tester).first;
        expect(workMainPet.left, greaterThanOrEqualTo(workPillRect.right - 8));
        expect(_jumpRect(tester).bottom, lessThanOrEqualTo(workMainPet.top));
        await _expectBothTappable(tester);
        await tester.pumpWidget(const SizedBox());
      });
    });
  }

  for (final agent in ['claude', 'agy']) {
    testWidgets('手機統籌頁最長跨分頁膠囊（「团队动态 ›」與「对话 ›」）：按鈕上移至膠囊上方，寵物保持在右側且兩者皆可點擊（$agent）', (tester) async {
      await withClock(tester.binding.clock, () async {
        _setViewport(tester, mobile: true);
        final h = _Harness();
        addTearDown(h.dispose);
        for (final tabLabel in ['团队动态', '对话']) {
          await tester.pumpWidget(
            h.build(
              feed: Fixed(_longEvents(working: true)),
              agent: agent,
              live: true,
              compacting: true,
              liveElsewhereLabel: tabLabel,
              crew: const ['sub-1', 'sub-2'],
            ),
          );
          for (var i = 0; i < 12; i++) {
            await tester.pump(const Duration(milliseconds: 120));
          }
          await _scrollUp(tester);
          for (var i = 0; i < 10; i++) {
            _expectNoOverlap(tester, pill: find.byType(LivePill));
            await tester.pump(const Duration(milliseconds: 160));
          }
          // 「回到最新」位於膠囊上方一列，主寵物保持在膠囊右側，不再突兀跳至左側。
          final pillRect = tester.getRect(find.byType(LivePill));
          final mainPet = _petRects(tester).first;
          expect(mainPet.left, greaterThanOrEqualTo(pillRect.right - 8));
          expect(_jumpRect(tester).bottom, lessThanOrEqualTo(mainPet.top));
          await _expectBothTappable(tester);
        }
        await tester.pumpWidget(const SizedBox());
      });
    });
  }

  for (final agent in ['claude', 'agy']) {
    testWidgets('手機只剩後台命令在跑時往上翻閱：按鈕上移至膠囊上方，寵物保持靠在膠囊右側且兩者皆可點擊（$agent）', (tester) async {
      await withClock(tester.binding.clock, () async {
        _setViewport(tester, mobile: true);
        final h = _Harness();
        addTearDown(h.dispose);
        final tasks = [
          const BackgroundTask(command: 'npm run dev -- --host 0.0.0.0', description: '前端开发服务', startedAt: 1000),
          const BackgroundTask(command: 'cargo watch -x test', description: '后端监控测试', startedAt: 2000),
        ];
        await tester.pumpWidget(h.build(feed: Fixed(_longEvents()), agent: agent, shells: tasks));
        for (var i = 0; i < 15; i++) {
          await tester.pump(const Duration(milliseconds: 80));
        }

        await _scrollUp(tester);
        final bgPill = find.byKey(h.stage.backgroundKey);
        _expectNoOverlap(tester, pill: bgPill);
        final bgRect = tester.getRect(bgPill);
        final bgPet = _petRects(tester).first;
        expect(bgPet.left, greaterThanOrEqualTo(bgRect.right - 8));
        await _expectBothTappable(tester);
        await tester.pumpWidget(const SizedBox());
      });
    });
  }

  testWidgets('手機統籌頁停下顯示團隊工作膠囊時往上翻閱：寵物不與「回到最新」重疊且皆可點擊', (tester) async {
    await withClock(tester.binding.clock, () async {
      _setViewport(tester, mobile: true);
      final h = _Harness();
      addTearDown(h.dispose);
      const pillState = TeamPillState(
        title: '第 42 批 · 前端布局优化',
        detail: '开发中 · 3 人工作中',
        busy: true,
        phase: TeamBatchPhase.developing,
        working: 3,
      );
      await tester.pumpWidget(
        h.build(
          feed: Fixed(_longEvents()),
          teamPill: (maxWidth) => TeamPill(state: pillState, maxWidth: maxWidth, onTap: () {}),
        ),
      );
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 80));
      }

      await _scrollUp(tester);
      _expectNoOverlap(tester, pill: find.byType(TeamPill));
      await _expectBothTappable(tester);
      await tester.pumpWidget(const SizedBox());
    });
  });

  testWidgets('電腦 1280×860 往上翻閱：寵物位置維持原位不變（空閒、工作中、後台命令）', (tester) async {
    _setViewport(tester, mobile: false);
    final h = _Harness();
    addTearDown(h.dispose);
    // 空閒：未捲動與捲動後，寵物基準位置不因按鈕出現而左移。
    await tester.pumpWidget(h.build(feed: Fixed(_longEvents()), mobile: false, reduce: true));
    await tester.pump();
    final idleBefore = _petRects(tester).first;
    await _scrollUp(tester);
    expect(tester.widget<JumpButton>(find.byType(JumpButton)).shown, isTrue);
    final idleAfter = _petRects(tester).first;
    expect(idleAfter.left, closeTo(idleBefore.left, 0.01));
    expect(idleAfter.right, closeTo(idleBefore.right, 0.01));
    _expectNoOverlap(tester);

    // 工作中：電腦版膠囊右側空間充裕，捲動後寵物仍在膠囊右側且不與按鈕重疊。
    await tester.pumpWidget(
      h.build(feed: Fixed(_longEvents(working: true)), live: true, liveElsewhereLabel: '团队动态', mobile: false),
    );
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 160));
    }
    await _scrollUp(tester);
    _expectNoOverlap(tester, pill: find.byType(LivePill));
    final pillRect = tester.getRect(find.byType(LivePill));
    final workingPet = _petRects(tester).first;
    expect(workingPet.left, greaterThanOrEqualTo(pillRect.right - 8));
    await tester.pumpWidget(const SizedBox());
  });

  // ── 膠囊放不下時：用時與分頁標示完整顯示、字級不縮放，模型名稱以省略號截斷（不再整個拿掉），讀屏標籤保留完整資訊且不含用時 ──
  for (final width in [390.0, 360.0, 320.0]) {
    testWidgets('手機寬度 ${width.toInt()} 最長工作膠囊（等子代理＋团队动态）：字級不縮小、模型省略號截斷、保留用時與分頁標示', (tester) async {
      _setViewport(tester, mobile: true, width: width);
      final h = _Harness();
      addTearDown(h.dispose);
      await tester.pumpWidget(
        h.build(
          feed: Fixed(_longEvents(working: true)),
          live: true,
          waiting: (agents: 2, workflows: 1),
          liveElsewhereLabel: '团队动态',
        ),
      );
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 120));
      }
      final livePill = find.byType(LivePill);
      // 不再使用 FittedBox(scaleDown) 整行縮小字級。
      expect(
        find.descendant(
          of: livePill,
          matching: find.byWidgetPredicate((w) => w is FittedBox && w.fit == BoxFit.scaleDown),
        ),
        findsNothing,
      );
      final pillRect = tester.getRect(livePill);
      // 狀態文字統一寫「等待中」，字高保持原字級（行高 16.8304，換算 11.61px，不縮小）。
      const waitingText = '等待中';
      final waitFinder = find.descendant(of: livePill, matching: find.text(waitingText));
      expect(waitFinder, findsAtLeastNWidgets(1));
      expect(tester.getRect(waitFinder.first).height, closeTo(16.8304, 0.3));
      // 390／360 寬度下模型名稱保留並以省略號截斷；320 極窄屏四段同出時固定後段已佔滿寬度，安全退讓模型欄且不溢位。
      final modelFinder = find.descendant(of: livePill, matching: find.textContaining('Opus 5.5', findRichText: true));
      if (width >= 360) {
        expect(modelFinder, findsAtLeastNWidgets(1));
      } else {
        expect(tester.takeException(), isNull);
      }
      // 「团队动态」分頁標示與用時皆保持完整且未縮小、完全落在膠囊範圍內。
      final tabFinder = find.descendant(of: livePill, matching: find.text('团队动态'));
      expect(tabFinder, findsAtLeastNWidgets(1));
      final tabRect = tester.getRect(tabFinder.first);
      expect(tabRect.height, closeTo(16.8304, 0.3));
      expect(tabRect.right, lessThanOrEqualTo(pillRect.right));
      // 讀屏標籤保留模型名、等待狀態與分頁標示，且不包含每秒變動的用時。
      final semHandle = tester.ensureSemantics();
      try {
        final sem = tester.getSemantics(
          find.descendant(
            of: livePill,
            matching: find.byWidgetPredicate((w) => w is Semantics && w.properties.liveRegion == true),
          ),
        );
        expect(sem.label, contains('查看团队动态中的当前进展'));
        expect(sem.label, contains('Opus 5.5'));
        expect(sem.label, contains(waitingText));
        expect(sem.label, contains('团队动态'));
        expect(sem.label, isNot(contains('13s')));
      } finally {
        semHandle.dispose();
      }

      await _scrollUp(tester);
      _expectNoOverlap(tester, pill: livePill);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('手機寬度 390「压缩中＋团队动态」：模型保留、狀態文字完整不截斷且字級不縮小', (tester) async {
    _setViewport(tester, mobile: true, width: 390);
    final h = _Harness();
    addTearDown(h.dispose);
    await tester.pumpWidget(
      h.build(feed: Fixed(_longEvents(working: true)), live: true, compacting: true, liveElsewhereLabel: '团队动态'),
    );
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 120));
    }
    final livePill = find.byType(LivePill);
    expect(
      find.descendant(
        of: livePill,
        matching: find.byWidgetPredicate((w) => w is FittedBox && w.fit == BoxFit.scaleDown),
      ),
      findsNothing,
    );
    final statusRect = tester.getRect(find.descendant(of: livePill, matching: find.text('压缩中')).first);
    expect(statusRect.height, closeTo(16.8304, 0.3));
    final semHandle = tester.ensureSemantics();
    try {
      final sem = tester.getSemantics(
        find.descendant(
          of: livePill,
          matching: find.byWidgetPredicate((w) => w is Semantics && w.properties.liveRegion == true),
        ),
      );
      expect(sem.label, contains('Opus 5.5'));
      expect(sem.label, contains('压缩中'));
      expect(sem.label, isNot(contains('13s')));
    } finally {
      semHandle.dispose();
    }
    await _scrollUp(tester);
    _expectNoOverlap(tester, pill: livePill);
    await tester.pumpWidget(const SizedBox());
  });

  // ── 減少動態效果時遇到長膠囊，按鈕位於膠囊上方一列，寵物穩定保持在膠囊右側且不與按鈕重疊 ──
  for (final width in [390.0, 360.0]) {
    testWidgets('手機寬度 ${width.toInt()} 減少動態效果＋長膠囊：按鈕位於膠囊上方，寵物保持在膠囊右側且不重疊按鈕', (tester) async {
      _setViewport(tester, mobile: true, width: width);
      final h = _Harness();
      addTearDown(h.dispose);
      await tester.pumpWidget(
        h.build(
          feed: Fixed(_longEvents(working: true)),
          live: true,
          compacting: true,
          liveElsewhereLabel: '团队动态',
          reduce: true,
        ),
      );
      await tester.pump(const Duration(milliseconds: 150));
      await _scrollUp(tester);
      final livePill = find.byType(LivePill);
      _expectNoOverlap(tester, pill: livePill);
      final pillRect = tester.getRect(livePill);
      final mainPet = _petRects(tester).first;
      expect(mainPet.left, greaterThanOrEqualTo(pillRect.right - 8), reason: '減少動態效果時寵物應保持在膠囊右側，不跳往左側');
      expect(_jumpRect(tester).bottom, lessThanOrEqualTo(mainPet.top));
      await tester.pumpWidget(const SizedBox());
    });
  }

  // ── 固定亂數驗證按鈕上移後主寵物與 3 隻小幫手全週期留在右側推拉且不與上方按鈕重疊 ──
  testWidgets('手機工作中固定亂數：按鈕位於上方一列，主寵物與 3 隻子代理小幫手全週期留在右側推拉且不重疊', (tester) async {
    _setViewport(tester, mobile: true, width: 390);
    Pet.debugRandom = () => math.Random(1);
    addTearDown(() => Pet.debugRandom = null);
    final h = _Harness();
    addTearDown(h.dispose);
    await tester.pumpWidget(
      h.build(feed: Fixed(_longEvents(working: true)), live: true, crew: const ['s1', 's2', 's3']),
    );
    // 先等主寵物貼上膠囊並讓小幫手登場，再往上翻閱顯示按鈕，持續推拉 120 步涵蓋往左推與往右拉極限。
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 160));
    }
    await _scrollUp(tester);
    final jump = _jumpRect(tester);
    var minPetTop = double.infinity;
    var maxPetRight = 0.0;
    for (var i = 0; i < 120; i++) {
      final pillRect = tester.getRect(find.byType(LivePill));
      final pets = _petRects(tester);
      expect(pets.first.left, greaterThanOrEqualTo(pillRect.right - 8));
      for (final rect in pets) {
        if (rect.top < minPetTop) minPetTop = rect.top;
        if (rect.right > maxPetRight) maxPetRight = rect.right;
        expect(rect.overlaps(jump), isFalse, reason: '第 $i 步寵物/小幫手 $rect 不得與按鈕 $jump 重疊');
      }
      await tester.pump(const Duration(milliseconds: 160));
    }
    expect(jump.bottom, lessThanOrEqualTo(minPetTop), reason: '按鈕底緣應全程位於主寵物與小幫手上方');
    expect(maxPetRight, lessThanOrEqualTo(384), reason: '寵物與小幫手不超出輸入卡右緣');
    await tester.pumpWidget(const SizedBox());
  });
}
