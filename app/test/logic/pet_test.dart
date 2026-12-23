// 搬自 web/src/pet.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/pet.dart';

/// 固定的亂數（每次跑都一樣）。用浮點數算，跟網頁端（JS 的數字是浮點數）得到同一串。
double Function() seeded([double seed = 7]) {
  var value = seed;
  return () {
    value = (value * 1103515245 + 12345) % 2147483648;
    return value / 2147483648;
  };
}

List<({PetState state, int wait})> walk(
  PetMood mood,
  num range,
  int ticks, {
  PetState? from,
  double Function()? random,
}) {
  final rand = random ?? seeded();
  var state = from ?? petStart(rand);
  final seen = <({PetState state, int wait})>[];
  for (var index = 0; index < ticks; index++) {
    final next = petTick(state, mood, range, rand);
    seen.add(next);
    state = next.state;
  }
  return seen;
}

void main() {
  group('像素寵物', () {
    test('平常一格一格走，腳輪流換，停一下、偶爾眨眼，走夠了坐下來休息，不會走出範圍', () {
      final seen = walk(PetMood.idle, 30, 3000);
      expect(seen.every((s) => s.state.x >= 0 && s.state.x <= 30), isTrue);
      final poses = {for (final s in seen) s.state.pose.name}.toList()..sort();
      expect(poses, ['base', 'blink', 'rest', 'step']);
      // 走一步照平常的速度；休息至少六秒、之後站起來。
      final steps = seen.where((s) => s.state.pose == PetPose.step);
      expect(steps.every((s) => s.wait == petPaceIdle), isTrue);
      final rests = seen.where((s) => s.state.pose == PetPose.rest);
      expect(rests.every((s) => s.wait >= 6000 && s.wait <= 11000), isTrue);
      final after = seen.indexWhere((s) => s.state.pose == PetPose.rest);
      expect(seen[after + 1].state.pose, PetPose.base);
      // 每一步只動一格。
      for (var index = 1; index < seen.length; index++) {
        expect((seen[index].state.x - seen[index - 1].state.x).abs(), lessThanOrEqualTo(1));
      }
    });

    test('走到頭就折回來', () {
      final seen = walk(PetMood.idle, 4, 400);
      expect(seen.any((s) => s.state.x == 4), isTrue);
      expect([for (var i = 1; i < seen.length; i++) seen[i]].any((s) => s.state.x == 0), isTrue);
      expect(seen.every((s) => s.state.x <= 4), isTrue);
    });

    test('工作中走得快一倍、不休息，排著的休息也拿掉', () {
      final seen = walk(PetMood.working, 30, 3000);
      expect(seen.any((s) => s.state.pose == PetPose.rest), isFalse);
      expect(seen.every((s) => s.wait <= 250), isTrue);
      expect(seen.where((s) => s.state.pose == PetPose.step).every((s) => s.wait == petPaceWorking), isTrue);
      final resting = petStart(seeded()).copyWith(queue: [(pose: PetPose.rest, wait: 9000)]);
      expect(petTick(resting, PetMood.working, 30, seeded()).state.pose, isNot(PetPose.rest));
    });

    test('等你回應：停在原地揮手（打招呼那張與原本那張輪流），不再走', () {
      final from = walk(PetMood.idle, 30, 40).last.state;
      final seen = walk(PetMood.asking, 30, 6, from: from);
      expect(
        seen.map((s) => s.state.pose.name),
        from.pose == PetPose.hello
            ? ['base', 'hello', 'base', 'hello', 'base', 'hello']
            : ['hello', 'base', 'hello', 'base', 'hello', 'base'],
      );
      expect(seen.every((s) => s.state.x == from.x && s.wait == petWave), isTrue);
      // 不等了就接著走。
      final back = petTick(seen.last.state, PetMood.idle, 30, seeded());
      expect(['step', 'base', 'blink', 'rest'], contains(back.state.pose.name));
    });

    test('輸入卡太窄走不動：留在原位，照樣停一下、眨眼、休息；變窄了把位置收回來', () {
      final seen = walk(PetMood.idle, 0, 400);
      expect(seen.every((s) => s.state.x == 0 && s.state.pose != PetPose.step), isTrue);
      expect(seen.any((s) => s.state.pose == PetPose.rest), isTrue);
      final far = petStart(seeded()).copyWith(x: 20, left: 5);
      expect(petTick(far, PetMood.idle, 8, seeded()).state.x, lessThanOrEqualTo(8));
    });
  });

  group('像素寵物這一刻在做什麼', () {
    test('連線中閃、等你問號、工作中推膠囊（看不到膠囊時快步走）、只剩後台命令時靠著膠囊', () {
      expect(petPlan(PetMood.connecting, typing: false, idleFor: 0, pill: true), PetPlan.connect);
      expect(petPlan(PetMood.asking, typing: true, idleFor: 0, pill: true), PetPlan.ask);
      expect(petPlan(PetMood.working, typing: false, idleFor: 0, pill: true), PetPlan.push);
      expect(petPlan(PetMood.working, typing: false, idleFor: 0, pill: false), PetPlan.run);
      expect(petPlan(PetMood.background, typing: false, idleFor: 0, pill: true), PetPlan.lean);
      // 終端畫面看不到後台膠囊：跟空著一樣。
      expect(petPlan(PetMood.background, typing: false, idleFor: 0, pill: false), PetPlan.walk);
    });
    test('空著：輸入框有字就唱歌，空了一分鐘就睡覺，不然走來走去', () {
      expect(petPlan(PetMood.idle, typing: true, idleFor: petSleepAfter * 5, pill: true), PetPlan.sing);
      expect(petPlan(PetMood.idle, typing: false, idleFor: petSleepAfter - 1, pill: true), PetPlan.walk);
      expect(petPlan(PetMood.idle, typing: false, idleFor: petSleepAfter, pill: true), PetPlan.sleep);
    });
  });

  group('推工作膠囊', () {
    test('先走到膠囊右邊，貼著了才一起移；往左推到頭停一下再往右拉，膠囊不超出範圍', () {
      final random = seeded();
      var state = pushStart(0);
      final seen = <({int pet, int pill, PetAct act, int wait})>[];
      for (var index = 0; index < 400; index++) {
        final next = pushTick(state, -12, 6, random);
        state = next.state;
        seen.add((pet: state.pet, pill: state.pill, act: next.act, wait: next.wait));
      }
      // 趕過去：一次兩格、走得快，還沒貼著時膠囊不動、不是推的樣子。
      expect(seen.take(6).map((s) => s.pet), [-2, -4, -6, -8, -10, -12]);
      expect(seen.take(6).every((s) => s.pill == 0 && s.act == PetAct.none), isTrue);
      expect(seen.take(6).every((s) => s.wait == petRushWait), isTrue);
      // 貼著之後寵物一直貼著膠囊（離原位 -12 步再加膠囊移的），膠囊在 ±6 步裡、左右都推到過。
      final pushing = seen.skip(6).toList();
      expect(pushing.every((s) => s.pet == -12 + s.pill && s.act == PetAct.push), isTrue);
      expect(pushing.every((s) => s.pill.abs() <= 6), isTrue);
      expect(pushing.any((s) => s.pill == -6) && pushing.any((s) => s.pill == 6), isTrue);
      // 每一步只動一格；推的一步比走路慢，到頭停一下。
      for (var index = 1; index < seen.length; index++) {
        expect((seen[index].pill - seen[index - 1].pill).abs(), lessThanOrEqualTo(1));
      }
      expect(pushing.any((s) => s.wait == petPush), isTrue);
      expect(pushing.any((s) => s.wait == 300), isTrue);
    });
    test('接手別隻推到一半的膠囊：先走到它現在的右緣貼著，再從那裡接著推，膠囊不跳回原位', () {
      final random = seeded();
      var state = pushStart(0, 8);
      final seen = <({int pet, int pill, PetAct act})>[];
      for (var index = 0; index < 60; index++) {
        final next = pushTick(state, -12, 10, random);
        state = next.state;
        seen.add((pet: state.pet, pill: state.pill, act: next.act));
      }
      // 膠囊現在在 8 步那裡，右緣在離原位 -12 + 8 = -4 步：一次兩格趕過去，膠囊留在原處等牠。
      expect(seen.take(2).map((s) => s.pet), [-2, -4]);
      expect(seen.take(2).every((s) => s.pill == 8 && s.act == PetAct.none), isTrue);
      // 貼上了才一起移，一直貼著；每一步膠囊只動一格。
      expect(seen.skip(2).every((s) => s.pet == -12 + s.pill && s.act == PetAct.push), isTrue);
      var last = 8;
      for (final step in seen) {
        expect((step.pill - last).abs(), lessThanOrEqualTo(1));
        last = step.pill;
      }
    });
    test('沒地方推就貼著原地使勁；範圍變小了把膠囊收回來', () {
      final touching = pushStart(-10).copyWith(pet: -10);
      final still = pushTick(touching, -10, 0, seeded());
      expect([still.state.pill, still.state.pet, still.act], [0, -10, PetAct.push]);
      final far = pushStart(-18).copyWith(pet: -18, pill: -8);
      final back = pushTick(far, -10, 3, seeded());
      expect(back.state.pill, greaterThanOrEqualTo(-3));
    });
  });

  group('靠著後台膠囊', () {
    test('趕過去（一次兩格，最後一步剩幾格走幾格），到了就靠著不動', () {
      var pet = 0;
      var pose = PetPose.base;
      final acts = <String>[];
      for (var index = 0; index < 5; index++) {
        final next = leanTick(pet, -5, pose);
        pet = next.pet;
        pose = next.pose == PetPose.step ? PetPose.step : PetPose.base;
        acts.add('$pet:${next.act == PetAct.none ? '' : next.act.name}:${next.wait}');
      }
      expect(acts, ['-2::$petRushWait', '-4::$petRushWait', '-5::$petRushWait', '-5:lean:null', '-5:lean:null']);
    });
  });

  group('小號寵物（子代理）', () {
    CrewAgent agent(String id, bool running, [int? startedAt]) =>
        (id: id, running: running, startedAt: startedAt, updatedAt: null);

    test('只跟著在跑的子代理，照開始的先後，最多三隻', () {
      expect(
        petCrew([
          agent('d', true, 40),
          agent('a', true, 10),
          agent('x', false, 5),
          agent('c', true, 30),
          agent('b', true, 20),
          agent('y', false, 1),
        ]),
        ['a', 'b', 'c'],
      );
      expect(petCrewMax, 3);
      // 不知道開始的時間：照最後的時間排。
      expect(petCrew([(id: 'late', running: true, startedAt: null, updatedAt: 50), agent('early', true, 10)]), [
        'early',
        'late',
      ]);
      expect(petCrew([]), isEmpty);
    });

    test('新來的排到最後面，還在的照原本的順序', () {
      var line = <CrewMember>[];
      line = crewLine(line, ['a', 'b'], 0);
      expect(line, const [CrewMember('a', null), CrewMember('b', null)]);
      line = crewLine(line, ['c', 'b', 'a'], 100);
      expect(line.map((m) => m.id), ['a', 'b', 'c']);
    });

    test('做完了的留在原位說拜拜，petBye 之後才走，後面的補上來', () {
      var line = crewLine([], ['a', 'b', 'c'], 0);
      line = crewLine(line, ['a', 'c'], 1000);
      expect(line, const [CrewMember('a', null), CrewMember('b', 1000), CrewMember('c', null)]);
      // 說拜拜的那一刻不因為又排一次隊就重算。
      expect(identical(crewLine(line, ['a', 'c'], 1200), line), isTrue);
      expect(crewWait(line, 1200), petBye - 200);
      line = crewLine(line, ['a', 'c'], 1000 + petBye);
      expect(line.map((m) => m.id), ['a', 'c']);
      expect(crewWait(line, 1000 + petBye), isNull);
    });

    test('第四個子代理等前面的做完才補進來，排在說拜拜的後面', () {
      var line = crewLine([], ['a', 'b', 'c'], 0);
      line = crewLine(line, ['a', 'c', 'd'], 500);
      expect(line.map((m) => '${m.id}${m.byeAt == null ? '' : '-'}'), ['a', 'b-', 'c', 'd']);
    });

    test('說著拜拜又跑起來的留下來', () {
      var line = crewLine([], ['a'], 0);
      line = crewLine(line, [], 100);
      expect(line, const [CrewMember('a', 100)]);
      line = crewLine(line, ['a'], 300);
      expect(line, const [CrewMember('a', null)]);
      expect(crewWait(line, 300), isNull);
    });

    test('沒有變就傳回原本那一份', () {
      final line = crewLine([], ['a', 'b'], 0);
      expect(identical(crewLine(line, ['a', 'b'], 50), line), isTrue);
      final empty = <CrewMember>[];
      expect(identical(crewLine(empty, [], 0), empty), isTrue);
    });

    test('幾隻說拜拜時，等最早說完的那一隻', () {
      const line = [CrewMember('a', 300), CrewMember('b', null), CrewMember('c', 100)];
      expect(crewWait(line, 200), petBye - 100);
      // 過了時間還沒排（計時器晚了）：馬上排。
      expect(crewWait(line, 100 + petBye + 50), 0);
    });

    test('後面排得下就都排在後面，膠囊照樣推得遠', () {
      // 電腦：後面還有 134 步、前面 90 步，一隻 13 步：三隻都在後面，膠囊照樣推 30 步。
      expect(crewFit(3, 134, 90, 13, 30), const CrewFit(back: 3, front: 0, room: 30));
      // 沒有小號的、量不到寬度：照原本的範圍推。
      expect(crewFit(0, 40, 40, 9, 30), const CrewFit(back: 0, front: 0, room: 30));
      expect(crewFit(2, 40, 40, 0, 30), const CrewFit(back: 0, front: 0, room: 30));
    });

    test('後面排不下的到膠囊前面拉著它；挑膠囊推得動的排法，推得動就多排在後面', () {
      // 手機：後面 24.5 步、前面 38 步，一隻 9 步。後兩隻前一隻只能推 6 步，後一隻前兩隻能推 15 步。
      expect(crewFit(3, 24.5, 38, 9, 30), const CrewFit(back: 1, front: 2, room: 15));
      // 兩隻：都在前面能推 20 步，但後一隻前一隻也推得動（15 步），多排在後面。
      expect(crewFit(2, 24.5, 38, 9, 30), const CrewFit(back: 1, front: 1, room: 15));
      expect(crewRoom, 12);
      // 兩邊加起來也排不下：排得下幾隻就幾隻。
      expect(crewFit(3, 10, 12, 9, 30), const CrewFit(back: 1, front: 1, room: 1));
      // 都排不下：小的先不出來，膠囊照原本的範圍推。
      expect(crewFit(2, 5, -3, 9, 20), const CrewFit(back: 0, front: 0, room: 20));
    });

    test('膠囊寬了一兩個像素：現在的排法多出去不到半隻就照舊，不換來換去', () {
      final now = crewFit(3, 24.5, 38, 9, 30);
      // 膠囊寬了，後面只剩 8 步（一隻 9 步）：還多出去不到半隻，照舊排、膠囊不往右推。
      expect(crewFit(3, 8, 38, 9, 30, now), const CrewFit(back: 1, front: 2, room: 0));
      // 多出去超過半隻：重新排（三隻都到前面，後面沒有小的就不限制往右推）。
      expect(crewFit(3, 4, 38, 9, 30, now), const CrewFit(back: 0, front: 3, room: 11));
      // 來了一隻：排到不用有誰換邊的那一邊（後兩隻前一隻也推得動，但前面那一隻就要換到後面）。
      expect(
        crewFit(3, 30, 38, 9, 30, const CrewFit(back: 1, front: 1, room: 12)),
        const CrewFit(back: 1, front: 2, room: 20),
      );
      expect(crewFit(3, 30, 38, 9, 30), const CrewFit(back: 2, front: 1, room: 12));
      // 電腦：後面排得下，新來的照樣排在後面（排到後面也沒有誰要換邊）。
      expect(
        crewFit(3, 134, 90, 13, 30, const CrewFit(back: 2, front: 0, room: 30)),
        const CrewFit(back: 3, front: 0, room: 30),
      );
      // 走了兩隻（現在的排法比要排的多）：重新排，只剩一隻時後面推得動，就在後面。
      expect(crewFit(1, 24.5, 38, 9, 30, now), const CrewFit(back: 1, front: 0, room: 15));
    });
  });
  // 網頁端寫在 styles.css（「像素小圖」那一段的 display: none），沒有 vitest 案例：照那幾條規則列出各種情況。
  group('petPerch', () {
    PetPerch? perch({
      bool noted = false,
      bool dockAttached = false,
      bool dispatching = false,
      bool subagentDock = false,
      bool keys = false,
      bool composer = true,
    }) => petPerch(
      noted: noted,
      dockAttached: dockAttached,
      dispatching: dispatching,
      subagentDock: subagentDock,
      keys: keys,
      composer: composer,
    );

    test('平常蹲在輸入卡上；工作小卡接在輸入卡上時改蹲在小卡上', () {
      expect(perch(), PetPerch.composer);
      expect(perch(dockAttached: true), PetPerch.dock);
    });

    test('輸入卡上面接著提示：哪裡都不蹲（會被擋住），小卡上也不蹲', () {
      expect(perch(noted: true), isNull);
      expect(perch(noted: true, dockAttached: true), isNull);
      expect(perch(noted: true, subagentDock: true), isNull);
      expect(perch(noted: true, keys: true), isNull);
    });

    test('上面有派出去的任务：輸入卡、鍵帽上都不蹲（會蓋住最後一列）；工作小卡接在輸入卡上時照樣蹲在小卡上', () {
      expect(perch(dispatching: true), isNull);
      expect(perch(dispatching: true, subagentDock: true), isNull);
      expect(perch(dispatching: true, keys: true), isNull);
      expect(perch(dispatching: true, dockAttached: true), PetPerch.dock);
    });

    test('僅有子代理小卡（無派出去的任务、無工作小卡、無提示）：蹲在子代理小卡上緣', () {
      expect(perch(subagentDock: true), PetPerch.dispatch);
      expect(perch(subagentDock: true, dockAttached: true), PetPerch.dock);
    });

    test('有鍵帽時蹲在鍵帽上；直接鍵入（輸入卡藏起來）又沒有鍵帽時沒有地方蹲', () {
      expect(perch(keys: true), PetPerch.keys);
      expect(perch(keys: true, composer: false), PetPerch.keys);
      expect(perch(composer: false), isNull);
    });
  });
}
