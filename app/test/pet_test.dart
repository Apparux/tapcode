// 輸入卡上的像素寵物（ui/pet.dart）：站在輸入卡右上角的邊上、空著時走來走去、點牠跳一下（點得到伸出輸入卡外的
// 身體，不會點到底下的對話區）、有字時坐著、等你時揮手、工作中走去貼著工作膠囊推它、只剩後台命令在跑時靠著「后台在跑」
// 膠囊、減少動態效果時不走。
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/pet.dart';
import 'package:tap_code/ui/icon.dart';
import 'package:tap_code/ui/pet.dart';

import 'login_test.dart' show phone, wrap;

class _Scene {
  final link = LayerLink();
  final host = GlobalKey();
  final draft = TextEditingController();
  final stage = PetStage();
  var under = 0;

  /// 會話畫面的樣子：上面是對話區（點了收起鍵盤，這裡記點了幾下），中間一顆工作膠囊（[pill] 時），底下是輸入卡；
  /// 寵物疊在最上層。
  Widget build({
    String agent = 'claude',
    PetMood mood = PetMood.idle,
    bool pill = false,
    bool background = false,
    bool reduce = false,
    List<String> crew = const [],
    double sink = 2,
    bool faded = false,
    bool pet = true,
  }) => wrap(
    Builder(
      builder: (context) => MediaQuery(
        data: MediaQuery.of(context).copyWith(disableAnimations: reduce),
        child: Stack(
          children: [
            Column(
              children: [
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: () => under++,
                    child: Stack(
                      children: [
                        if (pill)
                          Positioned(
                            left: 16,
                            right: 16,
                            bottom: 0,
                            child: Center(
                              key: stage.barKey,
                              child: PetPill(stage: stage, child: const SizedBox(width: 160, height: 34)),
                            ),
                          ),
                        // 只剩後台命令在跑：同一個位置的「后台在跑」膠囊。
                        if (background)
                          Positioned(
                            left: 16,
                            right: 16,
                            bottom: 0,
                            child: Center(child: SizedBox(key: stage.backgroundKey, width: 218, height: 33.4)),
                          ),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.all(6),
                  child: Stack(
                    key: host,
                    children: [
                      const SizedBox(height: 90, width: double.infinity),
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
            if (pet)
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
                  sink: sink,
                  faded: faded,
                ),
              ),
          ],
        ),
      ),
    ),
    Brightness.light,
  );
}

Rect mascot(WidgetTester tester) => tester.getRect(find.byType(MascotView));
MascotPose? pose(WidgetTester tester) => tester.widget<MascotView>(find.byType(MascotView)).pose;

void main() {
  for (final mobile in [true, false]) {
    testWidgets('Antigravity 主代理放大並保持貼邊，子代理沿用原尺寸（${mobile ? '手機' : '電腦'}）', (tester) async {
      tester.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 860);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final scene = _Scene();
      await tester.pumpWidget(scene.build(agent: 'agy'));
      await tester.pump();
      final card = tester.getRect(find.byKey(scene.host));
      final main = mascot(tester);
      expect(main.size, mobile ? const Size(48, 30) : const Size(57, 36));
      expect(main.bottom, closeTo(card.top + 2, 0.01));
      expect(main.right, closeTo(card.right - (mobile ? 22 : 26), 0.01));
      await tester.pumpWidget(scene.build(agent: 'agy', mood: PetMood.working, pill: true, crew: ['a', 'b']));
      for (var i = 0; i < 120 && find.byType(MascotView).evaluate().length < 3; i++) {
        await tester.pump(const Duration(milliseconds: 160));
      }
      final pets = tester.widgetList<MascotView>(find.byType(MascotView)).toList();
      expect(pets, hasLength(3));
      expect(Size(pets.first.width, pets.first.height), main.size);
      for (final helper in pets.skip(1)) {
        expect(Size(helper.width, helper.height), mobile ? const Size(16, 10) : const Size(24, 15));
      }
      await tester.pumpWidget(const SizedBox());
      scene.draft.dispose();
      scene.stage.dispose();
    });
  }

  testWidgets('站在輸入卡右上角的邊上，空著時走來走去', (tester) async {
    await phone(tester);
    final scene = _Scene();
    await tester.pumpWidget(scene.build());
    await tester.pump();
    final card = tester.getRect(find.byKey(scene.host));
    final home = mascot(tester);
    // 手機：32×20，離輸入卡右緣 22，腳踩進輸入卡上緣 2。
    expect(home.size, const Size(32, 20));
    expect(home.right, closeTo(card.right - 22, 0.01));
    expect(home.bottom, closeTo(card.top + 2, 0.01));
    final xs = <double>{};
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 250));
      xs.add(mascot(tester).left);
    }
    expect(xs.length, greaterThan(1));
    expect(xs.every((x) => x <= home.left && x >= card.left), isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('蹲在工作小卡上：腳踩進上緣 1（輸入卡是 2）', (tester) async {
    await phone(tester);
    final scene = _Scene();
    await tester.pumpWidget(scene.build(sink: 1));
    await tester.pump();
    final card = tester.getRect(find.byKey(scene.host));
    expect(mascot(tester).bottom, closeTo(card.top + 1, 0.01));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('輸入權在另一台：跟輸入卡一起變淡到 0.32（260ms），點牠時交給底下（輸入區整塊點不到）', (tester) async {
    await phone(tester);
    final scene = _Scene();
    await tester.pumpWidget(scene.build(faded: true));
    await tester.pump(const Duration(milliseconds: 300));
    final fade = find.descendant(of: find.byType(Pet), matching: find.byType(AnimatedOpacity));
    expect(tester.widget<AnimatedOpacity>(fade).opacity, 0.32);
    expect(
      tester.widget<IgnorePointer>(find.ancestor(of: fade, matching: find.byType(IgnorePointer)).first).ignoring,
      isTrue,
    );
    await tester.pumpWidget(scene.build());
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<AnimatedOpacity>(fade).opacity, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('點牠跳一下：點得到伸出輸入卡外的身體，底下的對話區收不到', (tester) async {
    await phone(tester);
    final scene = _Scene();
    // 空著時只左右走，不會轉（唱歌時左右搖，量上緣會差一截），上緣固定。
    await tester.pumpWidget(scene.build());
    await tester.pump(const Duration(milliseconds: 100));
    final before = mascot(tester);
    // 點身體的上半（在輸入卡外面、對話區裡）。
    await tester.tapAt(Offset(before.center.dx, before.top + 4));
    await tester.pump(const Duration(milliseconds: 150));
    expect(mascot(tester).top, lessThan(before.top - 3));
    expect(scene.under, 0);
    await tester.pump(const Duration(milliseconds: 500));
    expect(mascot(tester).top, closeTo(before.top, 0.01));
    // 有字時坐著。
    scene.draft.text = '你好';
    await tester.pump(const Duration(milliseconds: 100));
    expect(pose(tester), MascotPose.sit);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('等你時停下來揮手；工作中走去貼著工作膠囊推它', (tester) async {
    await phone(tester);
    final scene = _Scene();
    await tester.pumpWidget(scene.build(mood: PetMood.asking));
    final poses = <MascotPose?>{};
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: petWave));
      poses.add(pose(tester));
    }
    expect(poses, {MascotPose.hello, null});
    // 工作中：一次兩格趕過去，貼著膠囊的右緣，接著膠囊被推著移。
    await tester.pumpWidget(scene.build(mood: PetMood.working, pill: true));
    final shifts = <double>{};
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 160));
      shifts.add(scene.stage.pillShift.value);
    }
    expect(shifts.length, greaterThan(2));
    // 膠囊畫出來的位置（推開的那一截在 PetPill 裡面套的 translate 上）。
    final pill = tester.getRect(find.byKey(scene.stage.pillKey));
    final pet = mascot(tester);
    // 寵物的左緣貼著膠囊的右緣（多疊一步，2 像素），推的時候會前傾、後仰，差一兩格。
    expect((pet.left - (pill.right - 2)).abs(), lessThanOrEqualTo(4));
    // 不推了：膠囊放回原位。
    await tester.pumpWidget(scene.build());
    await tester.pump(const Duration(milliseconds: 100));
    expect(scene.stage.pillShift.value, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('推着胶囊时宠物被拿掉、胶囊还在：不在画面锁定中改胶囊位置，这一格画完放回原位', (tester) async {
    await phone(tester);
    final scene = _Scene();
    await tester.pumpWidget(scene.build(mood: PetMood.working, pill: true));
    for (var i = 0; i < 80 && scene.stage.pillShift.value == 0; i++) {
      await tester.pump(const Duration(milliseconds: 160));
    }
    expect(scene.stage.pillShift.value, isNot(0));
    // 同一格裡拿掉寵物（例如輸入卡上方出現提示，寵物不蹲了），膠囊那一層還在聽著推開的位置。
    await tester.pumpWidget(scene.build(mood: PetMood.working, pill: true, pet: false));
    expect(tester.takeException(), isNull);
    expect(scene.stage.pillShift.value, 0);
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('拿掉的不是正在推的那一隻，或这一格里另一只接手推：不把胶囊放回原位', (tester) async {
    await phone(tester);
    final stage = PetStage();
    addTearDown(stage.dispose);
    final pusher = Object();
    final other = Object();
    Widget scene({required bool dropper, bool takeover = false, Object? who}) => wrap(
      Column(
        children: [
          Center(
            key: stage.barKey,
            child: PetPill(stage: stage, child: const SizedBox(width: 160, height: 34)),
          ),
          if (dropper) _Dropper(stage: stage, pet: who ?? pusher, takeover: takeover ? other : null),
        ],
      ),
      Brightness.light,
    );

    // 另一隻接手：拿掉的那一隻放手後，同一格裡新的一隻開始推，膠囊留在推開的位置。
    stage.takePill(pusher);
    stage.pillShift.value = 30;
    await tester.pumpWidget(scene(dropper: true, takeover: true));
    await tester.pumpWidget(scene(dropper: false));
    expect(tester.takeException(), isNull);
    expect(stage.pillShift.value, 30);

    // 拿掉的不是正在推的那一隻（other 還在推）：不動膠囊。
    await tester.pumpWidget(scene(dropper: true, who: pusher));
    await tester.pumpWidget(scene(dropper: false));
    expect(stage.pillShift.value, 30);

    // 正在推的那一隻被拿掉：這一格畫完放回原位，不報錯。
    await tester.pumpWidget(scene(dropper: true, who: other));
    await tester.pumpWidget(scene(dropper: false));
    expect(tester.takeException(), isNull);
    expect(stage.pillShift.value, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('只剩後台命令在跑：趕到「后台在跑」膠囊右邊，往膠囊那邊斜著靠住不動', (tester) async {
    await phone(tester);
    final scene = _Scene();
    await tester.pumpWidget(scene.build(mood: PetMood.background, background: true));
    for (var i = 0; i < 80; i++) {
      await tester.pump(const Duration(milliseconds: 80));
    }
    final pill = tester.getRect(find.byKey(scene.stage.backgroundKey));
    final before = mascot(tester);
    // 站在離「貼著」兩步的地方，斜過去剛好碰到（網頁端 target + 2；background-closed-phone-light.txt：膠囊右緣 310、
    // 斜著的寵物左緣 308.6）。
    expect(before.left, greaterThan(pill.right - 4));
    expect(before.left, lessThan(pill.right + 8));
    // 靠著不動：再過一陣子位置一樣、往左斜。
    await tester.pump(const Duration(seconds: 2));
    expect(mascot(tester), before);
    final turn = tester.widgetList<Transform>(
      find.ancestor(of: find.byType(MascotView), matching: find.byType(Transform)),
    );
    expect(turn.any((transform) => transform.transform.getRotation().entry(1, 0) < -0.2), isTrue);
    // 沒有那顆膠囊（量不到）：照空著走，不會卡住。
    await tester.pumpWidget(scene.build(mood: PetMood.background));
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('按停止鍵：跳起來，工作膠囊先藏起來、碎片飛散，0.7 秒後收掉', (tester) async {
    await phone(tester);
    final scene = _Scene();
    await tester.pumpWidget(scene.build(mood: PetMood.working, pill: true));
    await tester.pump(const Duration(seconds: 2));
    scene.stage.smash();
    await tester.pump();
    expect(scene.stage.pillHidden.value, isTrue);
    expect(pose(tester), MascotPose.hello);
    await tester.pump(const Duration(milliseconds: 200));
    // 碎片：4×3 塊，蓋在膠囊原本的位置。
    expect(find.byType(DecoratedBox).evaluate().length, greaterThanOrEqualTo(12));
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('減少動態效果：不走，只照狀態換樣子', (tester) async {
    await phone(tester);
    final scene = _Scene();
    await tester.pumpWidget(scene.build(reduce: true));
    await tester.pump();
    final home = mascot(tester);
    for (var i = 0; i < 20; i++) {
      await tester.pump(const Duration(milliseconds: 250));
      expect(mascot(tester).left, home.left);
    }
    scene.draft.text = '有字';
    await tester.pump();
    expect(pose(tester), MascotPose.sit);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('子代理在跑：小號的貼上膠囊後才跳出來一起推；做完了揮手說拜拜，1.5 秒後走掉', (tester) async {
    await phone(tester);
    final scene = _Scene();
    // 還在走過去：小號的不出來。
    await tester.pumpWidget(scene.build(mood: PetMood.working, pill: true, crew: ['a', 'b']));
    await tester.pump(const Duration(milliseconds: 80));
    expect(find.byType(MascotView), findsOneWidget);
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 160));
    }
    expect(find.byType(MascotView), findsNWidgets(3));
    final card = tester.getRect(find.byKey(scene.host));
    final helpers = find.byType(MascotView).evaluate().skip(1).map((e) => tester.getRect(find.byWidget(e.widget)));
    for (final helper in helpers) {
      // 手機上一隻 16×10，腳踩進卡上緣 1，站在卡上緣平的那一段（扣掉圓角）。推的時候跟著前傾、後仰（6–8 度），
      // 量到的框會大一兩個像素。
      expect(helper.width, closeTo(16, 2));
      expect(helper.bottom, closeTo(card.top + 1, 2.5));
      expect(helper.left, greaterThanOrEqualTo(card.left + 14 - 1));
      expect(helper.right, lessThanOrEqualTo(card.right - 14 + 1));
    }
    // 第二個子代理做完了：那一隻說拜拜，之後走掉。
    await tester.pumpWidget(scene.build(mood: PetMood.working, pill: true, crew: ['a']));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('拜拜'), findsOneWidget);
    expect(find.byType(MascotView), findsNWidgets(3));
    await tester.pump(const Duration(milliseconds: 1600));
    await tester.pump(const Duration(milliseconds: 160));
    expect(find.text('拜拜'), findsNothing);
    expect(find.byType(MascotView), findsNWidgets(2));
    // 不推了（空下來）：小的收起來。
    await tester.pumpWidget(scene.build(crew: ['a']));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(MascotView), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('跟著每一幀平滑地走：趕去膠囊時一幀只挪不到一個像素，不是一步跳一格', (tester) async {
    await phone(tester);
    final scene = _Scene();
    await tester.pumpWidget(scene.build(mood: PetMood.working, pill: true));
    await tester.pump();
    final xs = <double>[];
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      xs.add(mascot(tester).left);
    }
    // 一次兩格（4 像素）、80 毫秒一步：一幀（16 毫秒）約 0.8 像素。
    for (var i = 1; i < xs.length; i++) {
      expect((xs[i] - xs[i - 1]).abs(), lessThan(1.5));
    }
    expect(xs.toSet().length, greaterThan(20));
    expect(xs.last, lessThan(xs.first - 10));
    await tester.pumpWidget(const SizedBox());
  });
}

/// 拿掉時照寵物的做法放手（[takeover] 有給時，同一格裡另一隻接手推）。
class _Dropper extends StatefulWidget {
  const _Dropper({required this.stage, required this.pet, this.takeover});

  final PetStage stage;
  final Object pet;
  final Object? takeover;

  @override
  State<_Dropper> createState() => _DropperState();
}

class _DropperState extends State<_Dropper> {
  @override
  void dispose() {
    widget.stage.dropPill(widget.pet);
    if (widget.takeover case final other?) widget.stage.takePill(other);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox(height: 10);
}
