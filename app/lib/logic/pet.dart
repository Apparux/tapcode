// 輸入卡上的像素寵物（ui/pet.dart）下一步做什麼：走一步、停一下、眨眼、休息、揮手，推工作膠囊、靠著後台
// 膠囊、坐著唱歌、睡覺；子代理在跑時幾隻小號的幫忙推。純函式，隨機數由呼叫的一方給（測試用固定的）。
// 搬自 web/src/pet.ts，名稱與數字一樣。
import 'dart:math' as math;

/// 會話現在怎樣：空著、CLI 在工作、在等你回應（批准、回答）、只剩後台命令在跑、連線中。
enum PetMood { idle, working, asking, background, connecting }

/// 用哪一張圖：base 是原本那張，step 是走路的另一步，sit 是坐著（唱歌）。
enum PetPose { base, step, blink, rest, hello, sit }

/// 姿勢之外跟著狀態的樣子：推膠囊時往前傾、靠著後台膠囊、唱歌冒音符、睡覺冒 z、等你時頭上一個問號、連線中一閃一閃。
enum PetAct { none, push, lean, sing, sleep, ask, connect }

/// 這一刻在做哪一種事（ui/pet.dart 照這個決定怎麼動）。
enum PetPlan { connect, ask, push, run, lean, sing, sleep, walk }

/// 像素寵物蹲在哪裡：工作小卡（`.tasks-perch`）、子代理小卡、鍵帽（`.keybar-perch`）或輸入卡（`.composer-perch`）。
enum PetPerch { dock, dispatch, keys, composer }

/// 牠蹲在哪裡（網頁端 styles.css「像素小圖」那一段哪一個 perch 顯示）；沒有地方蹲時是 null。[noted]：輸入卡上面接著提示
/// （`.dock > .dock-note`，會被擋住）；[dockAttached]：工作小卡接在輸入卡上（牠改蹲在小卡上）；[dispatching]：輸入卡上面有
/// 派出去的任务（`.dispatch-dock`，牠會蓋住最後一列）；[subagentDock]：僅有子代理小卡（無派出去的任务、無工作小卡）時
/// 蹲在子代理小卡上緣，不讓像素寵物與子代理小幫手因小卡出現而整隻消失；[keys]：有鍵帽；[composer]：輸入卡看得到
/// （直接鍵入時藏起來，又沒有鍵帽時沒有地方蹲）。
PetPerch? petPerch({
  required bool noted,
  required bool dockAttached,
  required bool dispatching,
  bool subagentDock = false,
  required bool keys,
  required bool composer,
}) {
  if (noted) return null;
  if (dockAttached) return PetPerch.dock;
  if (dispatching) return null;
  if (subagentDock) return PetPerch.dispatch;
  if (keys) return PetPerch.keys;
  return composer ? PetPerch.composer : null;
}

/// 空下來多久就睡覺（做完一輪、輸入框清空、剛打開閒著的會話都從頭算）。
const petSleepAfter = 60000;

/// 照狀態決定在做什麼：連線中一閃一閃；等你時揮手、頭上問號；工作中去推工作膠囊（看不到膠囊時照舊快步走）；
/// 只剩後台命令在跑時靠著那顆膠囊；空著時輸入框有字就坐著唱歌，空了一分鐘就睡覺，不然走來走去。
PetPlan petPlan(PetMood mood, {required bool typing, required num idleFor, required bool pill}) {
  if (mood == PetMood.connecting) return PetPlan.connect;
  if (mood == PetMood.asking) return PetPlan.ask;
  if (mood == PetMood.working) return pill ? PetPlan.push : PetPlan.run;
  if (mood == PetMood.background && pill) return PetPlan.lean;
  if (typing) return PetPlan.sing;
  return idleFor >= petSleepAfter ? PetPlan.sleep : PetPlan.walk;
}

int _between(double Function() random, num low, num high) => (low + random() * (high - low)).round();

PetPose _flip(PetPose pose) => pose == PetPose.step ? PetPose.base : PetPose.step;

/// 推膠囊（工作中）：都以「步」算（一步 ui/pet.dart 的 petStepPx），負的往左。
class PushState {
  const PushState({required this.pet, required this.pill, required this.dir, required this.pause, required this.pose});

  /// 寵物離原位幾步。
  final int pet;

  /// 膠囊離原位幾步。
  final int pill;

  /// 接著往哪邊：-1 往左推、1 往右拉。
  final int dir;

  /// 還要停幾下（推到頭、偶爾喘口氣）。
  final int pause;
  final PetPose pose;

  PushState copyWith({int? pet, int? pill, int? dir, int? pause, PetPose? pose}) => PushState(
    pet: pet ?? this.pet,
    pill: pill ?? this.pill,
    dir: dir ?? this.dir,
    pause: pause ?? this.pause,
    pose: pose ?? this.pose,
  );
}

/// 推膠囊一步多久：比走路慢一點，看起來推得動但有點重。
const petPush = 160;

/// 趕過去（推膠囊、靠著後台膠囊）一次走兩格、走得快：膠囊在輸入卡中間，離原位常常有一兩百像素。
const petRushStride = 2;
const petRushWait = 80;

/// 開始推：寵物離原位 [pet] 步，膠囊離原位 [pill] 步（別隻推到一半換牠接手時不是 0，從那裡接著推）。
PushState pushStart(int pet, [int pill = 0]) => PushState(pet: pet, pill: pill, dir: -1, pause: 0, pose: PetPose.base);

/// 推膠囊的下一步：先走到膠囊右邊（寵物離原位 [target] 步時剛好貼著膠囊原位的右緣），貼著了就跟膠囊一起
/// 左右移：往左推、推到頭（膠囊離原位 [range] 步）停一下再往右拉，偶爾停下來喘口氣。沒地方推（range 0）就
/// 貼著膠囊原地使勁。傳回新的狀態、等多久再走下一步，與這一步的樣子（還在走過去時不是 push）。
({PushState state, int wait, PetAct act}) pushTick(PushState state, int target, num range, double Function() random) {
  final room = math.max(0, range.floor());
  // 膠囊的位置照現在能推的範圍收回來（視窗變窄了）。
  final pill = state.pill.clamp(-room, room).toInt();
  final touch = target + pill;
  if (state.pet != touch) {
    final gap = touch - state.pet;
    final pet = state.pet + gap.sign * math.min<int>(petRushStride, gap.abs());
    return (state: state.copyWith(pet: pet, pill: pill, pose: _flip(state.pose)), wait: petRushWait, act: PetAct.none);
  }
  if (state.pause > 0) {
    return (state: state.copyWith(pill: pill, pause: state.pause - 1, pose: PetPose.base), wait: 300, act: PetAct.push);
  }
  if (room == 0) return (state: state.copyWith(pill: pill, pose: _flip(state.pose)), wait: 400, act: PetAct.push);
  final next = pill + state.dir;
  if (next.abs() > room) {
    return (
      state: state.copyWith(
        pill: pill,
        dir: state.dir == -1 ? 1 : -1,
        pause: _between(random, 2, 4),
        pose: PetPose.base,
      ),
      wait: 300,
      act: PetAct.push,
    );
  }
  // 偶爾停下來喘口氣。
  final rest = random() < 0.04 ? _between(random, 2, 5) : 0;
  return (
    state: PushState(pet: target + next, pill: next, dir: state.dir, pause: rest, pose: _flip(state.pose)),
    wait: petPush,
    act: PetAct.push,
  );
}

/// 走過去靠著後台膠囊：趕到 [target]（貼著膠囊右緣），到了就靠著不動（wait 是 null）。
({int pet, PetPose pose, int? wait, PetAct act}) leanTick(int pet, int target, PetPose pose) {
  if (pet == target) return (pet: pet, pose: PetPose.base, wait: null, act: PetAct.lean);
  final gap = target - pet;
  return (
    pet: pet + gap.sign * math.min<int>(petRushStride, gap.abs()),
    pose: _flip(pose),
    wait: petRushWait,
    act: PetAct.none,
  );
}

class PetState {
  const PetState({
    required this.x,
    required this.dir,
    required this.left,
    required this.walked,
    required this.restAfter,
    required this.pose,
    required this.queue,
  });

  /// 離開原位往左走了幾步（0 是原位，最多走到 range）。
  final int x;

  /// 往哪邊走：1 往左（離開原位）、-1 往右（走回來）。
  final int dir;

  /// 這一段還要走幾步，走完停一下。
  final int left;

  /// 上次休息之後走了幾步；走到 restAfter 就坐下來休息。
  final int walked;
  final int restAfter;
  final PetPose pose;

  /// 排好接著要做的（眨眼之後站著、休息之後起來）。
  final List<({PetPose pose, int wait})> queue;

  PetState copyWith({
    int? x,
    int? dir,
    int? left,
    int? walked,
    int? restAfter,
    PetPose? pose,
    List<({PetPose pose, int wait})>? queue,
  }) => PetState(
    x: x ?? this.x,
    dir: dir ?? this.dir,
    left: left ?? this.left,
    walked: walked ?? this.walked,
    restAfter: restAfter ?? this.restAfter,
    pose: pose ?? this.pose,
    queue: queue ?? this.queue,
  );
}

/// 走一步多久（毫秒）：平常慢慢走，CLI 工作中走快一倍。
const petPaceIdle = 200;
const petPaceWorking = 100;

/// 揮手換一次手的間隔。
const petWave = 420;

PetState petStart([double Function()? random]) => PetState(
  x: 0,
  dir: 1,
  left: 0,
  walked: 0,
  restAfter: _between(random ?? math.Random().nextDouble, 60, 120),
  pose: PetPose.base,
  queue: const [],
);

/// 下一步：在等你就停下來揮手（打招呼那張與原本那張輪流）；排好的先做；這一段走完了就停一下（偶爾
/// 眨眼），平常走夠了就坐下來休息一陣子（工作中不休息、也很少停）；不然往這一段的方向走一步，走到頭
/// 就折回來。[range] 是最多能離開原位幾步（輸入卡變窄了就把位置收回來）。傳回新的狀態與等多久再走下一步。
({PetState state, int wait}) petTick(PetState state, PetMood mood, num range, double Function() random) {
  final room = math.max(0, range.floor());
  final x = math.min(state.x, room);
  if (mood == PetMood.asking) {
    final pose = state.pose == PetPose.hello ? PetPose.base : PetPose.hello;
    return (state: state.copyWith(x: x, pose: pose, queue: const []), wait: petWave);
  }
  final working = mood == PetMood.working;
  // 工作中不休息：排著的休息拿掉。
  final queue = working
      ? [
          for (final item in state.queue)
            if (item.pose != PetPose.rest) item,
        ]
      : state.queue;
  if (queue.isNotEmpty) {
    final next = queue.first;
    return (state: state.copyWith(x: x, pose: next.pose, queue: queue.sublist(1)), wait: next.wait);
  }
  if (state.left <= 0 || room == 0) {
    // 這一段走完了：決定下一段往哪走、走多遠，先停一下（或休息）。
    final dir = x <= 0
        ? 1
        : x >= room
        ? -1
        : random() < 0.35
        ? -state.dir
        : state.dir;
    final left = room == 0
        ? 0
        : working
        ? _between(random, 10, 40)
        : _between(random, 6, 24);
    final base = state.copyWith(x: x, dir: dir, left: left, queue: const []);
    if (!working && state.walked >= state.restAfter) {
      return (
        state: base.copyWith(
          pose: PetPose.rest,
          walked: 0,
          restAfter: _between(random, 60, 120),
          queue: const [(pose: PetPose.base, wait: 300)],
        ),
        wait: _between(random, 6000, 11000),
      );
    }
    if (working) {
      // 工作中很少停，停也只停一下。
      return random() < 0.25
          ? (state: base.copyWith(pose: PetPose.base), wait: 250)
          : (state: base.copyWith(pose: PetPose.base), wait: petPaceWorking);
    }
    final pause = _between(random, 700, 2400);
    if (random() < 0.35) {
      return (state: base.copyWith(pose: PetPose.blink, queue: [(pose: PetPose.base, wait: pause - 140)]), wait: 140);
    }
    // 不能走（輸入卡太窄）也照樣停一下、眨眼、休息，只是不移動；休息照停的時間算。
    return (state: base.copyWith(pose: PetPose.base, walked: room == 0 ? state.walked + 8 : state.walked), wait: pause);
  }
  // 走一步：到頭就折回來；腳一步換一張。
  var dir = state.dir;
  var next = x + dir;
  if (next < 0 || next > room) {
    dir = -dir;
    next = x + dir;
  }
  return (
    state: state.copyWith(
      x: next,
      dir: dir,
      left: state.left - 1,
      walked: state.walked + 1,
      pose: _flip(state.pose),
      queue: const [],
    ),
    wait: working ? petPaceWorking : petPaceIdle,
  );
}

/// 小號寵物最多幾隻：在跑的子代理一個一隻（排在大的那一隻後面或膠囊前面，一起推工作膠囊）。
const petCrewMax = 3;

/// 子代理做完了，牠那一隻揮手說拜拜多久才走（揮手三下與跳一下淡掉加起來一樣長）。
const petBye = 1500;

/// 一個子代理在跑沒有、什麼時候開始的（petCrew 只看這些）。
typedef CrewAgent = ({String id, bool running, int? startedAt, int? updatedAt});

/// 小號寵物跟著哪幾個子代理：在跑的，照開始的先後（先開的排前面），最多 [petCrewMax] 個。
List<String> petCrew(Iterable<CrewAgent> agents) {
  int at(CrewAgent agent) => agent.startedAt ?? agent.updatedAt ?? 0;
  final running = [
    for (final agent in agents)
      if (agent.running) agent,
  ];
  // 照開始的先後；一樣時照原本的順序（跟 JS 的 sort 一樣穩定）。
  final order = [for (var i = 0; i < running.length; i++) i]
    ..sort((a, b) {
      final by = at(running[a]).compareTo(at(running[b]));
      return by != 0 ? by : a.compareTo(b);
    });
  return [for (final i in order.take(petCrewMax)) running[i].id];
}

/// 排隊的一隻小號寵物：跟著哪個子代理，什麼時候開始說拜拜（子代理做完了；還在跑是 null）。
class CrewMember {
  const CrewMember(this.id, this.byeAt);

  final String id;
  final num? byeAt;

  @override
  bool operator ==(Object other) => other is CrewMember && other.id == id && other.byeAt == byeAt;

  @override
  int get hashCode => Object.hash(id, byeAt);

  @override
  String toString() => 'CrewMember($id, $byeAt)';
}

/// 小號寵物排的隊（照這個順序排位置：先排滿大的那一隻後面，再排到膠囊前面，見 crewFit）：還在的照原本的
/// 順序，新來的排到最後面；子代理做完了的留在原位說拜拜，[petBye] 之後才離開（後面的再走上來補位）；說著
/// 拜拜又跑起來的（又被叫去做事）留下來。沒有變就傳回原本那一份（不必重畫）。
List<CrewMember> crewLine(List<CrewMember> line, List<String> crew, num now) {
  final next = <CrewMember>[];
  for (final member in line) {
    if (crew.contains(member.id)) {
      next.add(member.byeAt == null ? member : CrewMember(member.id, null));
    } else if (member.byeAt == null) {
      next.add(CrewMember(member.id, now));
    } else if (now - member.byeAt! < petBye) {
      next.add(member);
    }
  }
  for (final id in crew) {
    if (!line.any((member) => member.id == id)) next.add(CrewMember(id, null));
  }
  final same = next.length == line.length && [for (var i = 0; i < next.length; i++) next[i] == line[i]].every((x) => x);
  return same ? line : next;
}

/// 多久之後有一隻說完拜拜（到時候要再排一次隊）；沒有在說拜拜的是 null。
num? crewWait(List<CrewMember> line, num now) {
  final ends = [
    for (final member in line)
      if (member.byeAt != null) member.byeAt! + petBye - now,
  ];
  return ends.isEmpty ? null : math.max(0, ends.reduce(math.min));
}

/// 小號寵物怎麼排：大的那一隻後面幾隻、膠囊前面（左邊，拉著它）幾隻，與膠囊還能左右推幾步。
class CrewFit {
  const CrewFit({required this.back, required this.front, required this.room});

  final int back;
  final int front;
  final int room;

  @override
  bool operator ==(Object other) =>
      other is CrewFit && other.back == back && other.front == front && other.room == room;

  @override
  int get hashCode => Object.hash(back, front, room);

  @override
  String toString() => 'CrewFit(back: $back, front: $front, room: $room)';
}

/// 膠囊左右各推得了這麼多步，就看得出來在推（小號寵物怎麼排時，推得更遠不再加分）。
const crewRoom = 12;

/// 推膠囊時小號寵物怎麼排（都以步算）：排在大的那一隻後面（右邊；牠貼著膠囊時，後面到卡上緣平的那一段的盡頭
/// 還有 [back] 步）或膠囊前面（左邊拉著它；膠囊左緣到另一頭還有 [front] 步），一隻佔 [size] 步，排了的那一邊
/// 膠囊就推不了那麼遠（本來最多 [room] 步）。挑排法照這個順序比：排下最多隻（最多 [want] 隻）、膠囊推得動
/// （推得了 [crewRoom] 步就夠）、比起現在的排法（[kept]）要換邊的少、多排在後面。膠囊上的字（用時）變了、
/// 寬了一兩個像素時，現在的排法多出去不到半隻、也沒有排得下更多隻的排法，就照舊（不會換來換去）。
CrewFit crewFit(int want, num back, num front, num size, int room, [CrewFit? kept]) {
  if (want <= 0 || !(size > 0)) return CrewFit(back: 0, front: 0, room: room);
  int reach(int behind, int ahead) => math.max(
    0,
    [room, behind > 0 ? back - behind * size : room, ahead > 0 ? front - ahead * size : room].reduce(math.min).floor(),
  );
  // 原本排著的（隊伍前面那幾隻；新來的排在最後面）有幾隻要換邊：後面排幾隻變了，夾在中間的就要換。
  final placed = kept == null ? 0 : math.min(kept.back + kept.front, want);
  int turns(CrewFit fit) => kept == null ? 0 : (math.min(fit.back, placed) - math.min(kept.back, placed)).abs().toInt();
  List<int> score(CrewFit fit) => [fit.back + fit.front, math.min(fit.room, crewRoom), -turns(fit), fit.back];
  bool better(List<int> a, List<int> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return a[i] > b[i];
    }
    return false;
  }

  var best = CrewFit(back: 0, front: 0, room: room);
  for (var behind = math.min(want, math.max(0, (back / size).floor())); behind >= 0; behind--) {
    final ahead = math.min(want - behind, math.max(0, (front / size).floor()));
    final fit = CrewFit(back: behind, front: ahead, room: reach(behind, ahead));
    if (better(score(fit), score(best))) best = fit;
  }
  if (kept != null && kept.back + kept.front <= want && kept.back + kept.front >= best.back + best.front) {
    bool over(int count, num space) => count > 0 && count * size - space >= size / 2;
    if (!over(kept.back, back) && !over(kept.front, front)) {
      return CrewFit(back: kept.back, front: kept.front, room: reach(kept.back, kept.front));
    }
  }
  return best;
}
