// 輸入卡上緣的像素寵物（網頁端 web/src/Pet.tsx 與 styles.css 的「像素小圖」；下一步做什麼見 logic/pet.dart）：
// - 空著：一格一格地走來走去，停一下、偶爾眨眼，走夠了坐下來休息；空下來一分鐘就趴著睡覺（冒 z），不再走。
// - 輸入框有字：伸個懶腰醒來，坐著唱歌（冒音符、左右搖）。
// - 工作中：走到「工作中」膠囊右邊，推著它左右移（往左推、往右拉）；看不到膠囊時照舊快步走。
// - 等你回應：停下來揮手，頭上一個問號。連線中：一閃一閃，頭上寫「连接中…」。按停止鍵：跳起來把工作膠囊打碎。
// 做完一輪（工作中 → 空下來）跳一下，點牠也跳一下（也會叫醒牠）。看不到（別的會話）時停著；系統要求減少動態
// 效果時不走、不推、不碎，只照狀態換樣子。
// - 子代理在跑：一個一隻小號的幫忙推（最多三隻，排在牠後面，排不下的到膠囊前面拉著）；子代理做完了，
//   那一隻揮手說「拜拜」走掉。
// - 只剩後台命令在跑：走到「后台在跑」膠囊右邊，身體往膠囊那邊斜、靠著它不動（[PetStage.backgroundKey]）。
// 還沒有的：工作小卡與鍵帽上的寵物、設定裡關掉「像素小图」。
//
// 擺法：牠疊在會話畫面最上層（會話畫面的 Stack 最後一個），用 CompositedTransformFollower 跟著輸入卡的右上角
// （輸入卡那邊放一個 CompositedTransformTarget）。不放在 Overlay：手機的會話欄抽屜跟會話畫面在同一層，放在
// Overlay 會蓋在抽屜上面；也不放在輸入卡的 Stack 裡：牠的身體伸出輸入卡外，那一段點不到。
// 量位置（膠囊在哪、能推多遠）都換算到輸入卡自己的座標：電腦上整個畫面放大 14/13，混用全域座標會差一截。
import 'dart:async';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../cli/index.dart' show cliOf;
import '../logic/pet.dart';
import '../theme/theme.dart';
import 'controls.dart' show mix;
import 'icon.dart';
import 'ui_scale.dart';

/// 推膠囊時膠囊離原位最多幾步（兩邊還要留空，見 _reach）。
const _pushMax = 30;

/// 連線中要過這麼久還沒連上才閃（打開會話、切過來時本來就要連一下）。
const _connectAfter = 800;

/// 小號寵物之間空幾個像素。
const _crewGap = 2;

/// 膠囊前面那一隻疊進膠囊左緣幾個像素（看起來拉著它，跟大的那一隻在右邊一樣）。
const _crewTouch = 2;

/// 前面那一隻走了，後面的走上來補位：一步走幾個像素（比大的那一隻推一步快，趕得上）。
const _crewStride = 4;

/// 寵物（含傾斜與小幫手）與「回到最新」按鈕之間的最小淨空（CSS 像素）。
const _jumpGap = 6;

/// 輸入卡的圓角：小號寵物站在卡上緣平的那一段，扣掉兩邊的圓角（網頁端讀輸入卡算好的 border-top-left-radius：手機是
/// `calc(var(--radius-lg) * 14 / 12)`，官方 14，主題可以改）。
double get _corner => TapSizes.radiusLg * 14 / 12;

/// 會話裡寵物與工作膠囊之間的聯絡：膠囊在哪（[pillKey]）、膠囊那一列多寬（[barKey]）、被推到哪（[pillShift]，
/// 像素）、打碎時先藏起來（[pillHidden]）；停止鍵叫 [smash]。會話畫面建一份，交給對話視圖與寵物。
class PetStage {
  final pillKey = GlobalKey(debugLabel: 'pet-pill');

  /// 只剩後台命令在跑時的「后台在跑」膠囊（寵物靠著它）。
  final backgroundKey = GlobalKey(debugLabel: 'pet-background');
  final barKey = GlobalKey(debugLabel: 'pet-bar');

  /// 「回到最新」按鈕的位置與是否可見：手機寬度不足時寵物主動讓位，不遮擋按鈕。
  final jumpKey = GlobalKey(debugLabel: 'pet-jump');
  final jumpShown = ValueNotifier<bool>(false);
  final pillShift = ValueNotifier<double>(0);
  final pillHidden = ValueNotifier<bool>(false);
  final _smashers = <VoidCallback>{};
  Timer? _unhide;
  var _disposed = false;

  /// 正在推膠囊的那一隻寵物（換到另一張卡上時，新的那一隻接手）。
  Object? _pusher;

  /// 目前顯示「回到最新」按鈕的對話視圖：切分頁卸載舊視圖時不誤關新視圖的狀態。
  Object? _jumpOwner;

  /// 更新「回到最新」按鈕的可見狀態；若處於畫面鎖定期間則延至本幀結束再通知，避免觸發框架斷言。
  void setJumpShown(Object owner, bool shown) {
    if (shown) {
      _jumpOwner = owner;
    } else if (_jumpOwner != null && _jumpOwner != owner) {
      return;
    } else {
      _jumpOwner = null;
    }
    final next = _jumpOwner != null;
    if (jumpShown.value == next) return;
    if (SchedulerBinding.instance.schedulerPhase != SchedulerPhase.persistentCallbacks) {
      jumpShown.value = next;
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      final current = _jumpOwner != null;
      if (jumpShown.value != current) jumpShown.value = current;
    });
  }

  /// [pet] 開始推膠囊（從膠囊現在的位置接著推）。
  void takePill(Object pet) => _pusher = pet;

  /// [pet] 不推了：[reset] 時膠囊放回原位（平滑滑回時由寵物自己逐格寫，傳 false）。另一隻寵物已經接手推時不動膠囊。
  /// 寵物拿掉（dispose）發生在框架整理畫面、元件樹鎖定的期間：這時改 [pillShift] 會讓膠囊那一層在鎖定中標記重建，
  /// 除錯模式報錯（正式建置只是下一格才重畫），所以延到這一格畫完再放回；這之間另一隻寵物接手了就不放回。
  void dropPill(Object pet, {bool reset = true}) {
    if (_pusher != null && _pusher != pet) return;
    _pusher = null;
    if (!reset) return;
    if (SchedulerBinding.instance.schedulerPhase != SchedulerPhase.persistentCallbacks) {
      pillShift.value = 0;
      return;
    }
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && _pusher == null) pillShift.value = 0;
    });
  }

  /// 按了停止鍵：看得到的寵物跳起來把工作膠囊打碎。
  void smash() {
    for (final smasher in [..._smashers]) {
      smasher();
    }
  }

  /// 膠囊先藏起來（CLI 停下來後它自己就不見了，停不下來時 4 秒後再露出來）。
  void hidePill() {
    pillHidden.value = true;
    _unhide?.cancel();
    _unhide = Timer(const Duration(seconds: 4), () => pillHidden.value = false);
  }

  /// 膠囊拿掉了（CLI 停下來）：下一顆從原位、看得到的開始。
  void pillGone() {
    _unhide?.cancel();
    if (_disposed) return;
    pillHidden.value = false;
    pillShift.value = 0;
  }

  void dispose() {
    _disposed = true;
    _unhide?.cancel();
    jumpShown.dispose();
    pillShift.dispose();
    pillHidden.dispose();
  }
}

/// 工作膠囊外面包這一層：寵物推它時跟著移、打碎時藏起來；拿掉時把推開的位置還回去。
class PetPill extends StatefulWidget {
  const PetPill({super.key, required this.stage, required this.child});

  final PetStage? stage;
  final Widget child;

  @override
  State<PetPill> createState() => _PetPillState();
}

class _PetPillState extends State<PetPill> {
  late final PetStage? _stage = widget.stage;

  @override
  void dispose() {
    _stage?.pillGone();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final stage = widget.stage;
    if (stage == null) return widget.child;
    return ValueListenableBuilder(
      valueListenable: stage.pillHidden,
      builder: (context, hidden, child) => Visibility.maintain(visible: !hidden, child: child!),
      child: ValueListenableBuilder(
        valueListenable: stage.pillShift,
        // 推的時候只挪這一層，不重畫對話區（膠囊本身也自己一層）。
        builder: (context, shift, child) => RepaintBoundary(
          child: Transform.translate(offset: Offset(shift, 0), child: child),
        ),
        child: KeyedSubtree(
          key: stage.pillKey,
          child: RepaintBoundary(child: widget.child),
        ),
      ),
    );
  }
}

class Pet extends StatefulWidget {
  const Pet({
    super.key,
    required this.link,
    required this.host,
    required this.agent,
    this.mood = PetMood.idle,
    this.stage,
    this.draft,
    this.active = true,
    this.crew = const [],
    this.sink = 2,
    this.faded = false,
  });

  /// 牠站的那張卡右上角的 CompositedTransformTarget（輸入卡、工作小卡或鍵帽）。
  final LayerLink link;

  /// 腳踩進那張卡的上緣多少（CSS 像素，滑鼠操作時再乘 desktopPx）：輸入卡、鍵帽 2（`.composer-perch` 的
  /// `margin-bottom: -2px`），工作小卡 1（`.chat-tasks .tasks-perch`）。
  final double sink;

  /// 輸入權在另一台：跟輸入卡一起變淡（`.dock-input.is-away` 的透明度 0.32，260ms），點不到。
  final bool faded;

  /// 輸入卡（牠站的那張卡）：走路的範圍、推膠囊的位置照它量。
  final GlobalKey host;

  /// 會話的 CLI：照它挑吉祥物與像素圖示的顏色（終端與加進來的 CLI 用預設的 CLI 的）。
  final String? agent;
  final PetMood mood;
  final PetStage? stage;

  /// 輸入框的內容：有字時坐著唱歌，清空了從頭算一分鐘再睡。
  final ValueListenable<TextEditingValue>? draft;

  /// 這個會話看得到（不是藏在後面的另一個會話）。
  final bool active;

  /// 在跑的子代理（最多三個，照開始的先後，見 logic/pet.dart 的 petCrew）：一個一隻小號的寵物，大的那一隻
  /// 貼著工作膠囊推的時候排在牠後面（排不下的到膠囊前面拉著它）一起推；做完了那一隻揮手說「拜拜」走掉。
  final List<String> crew;

  /// 測試用：給固定的亂數（截圖測試裡寵物每次走到同一個地方）。
  @visibleForTesting
  static math.Random Function()? debugRandom;

  @override
  State<Pet> createState() => _PetState();
}

/// 系統要求減少動態效果時：不走、不推，只照這一刻在做什麼換樣子。
const _stillActs = {
  PetPlan.connect: PetAct.connect,
  PetPlan.ask: PetAct.ask,
  PetPlan.sleep: PetAct.sleep,
  PetPlan.sing: PetAct.sing,
};

/// 現在幾毫秒（clock 套件：測試裡跟著假的時間走）。
int _now() => clock.now().millisecondsSinceEpoch;

class _PetState extends State<Pet> with SingleTickerProviderStateMixin {
  final _random = Pet.debugRandom?.call() ?? math.Random();
  double _rand() => _random.nextDouble();

  late PetState _walk = petStart(_rand);
  PushState? _push;

  /// 離原位幾步（負的往左）：走路、推膠囊都從這裡接著。
  var _offset = 0;
  var _pose = PetPose.base;
  var _act = PetAct.none;

  /// 往哪邊使勁：-1 往左推（往前傾）、1 往右拉（往後仰）、0 沒有。
  var _dir = 0;

  /// 空下來的時候：一分鐘後睡覺。
  var _idleSince = _now();

  /// 什麼時候變成這個狀態（連線中要過一下才閃）。
  var _moodAt = _now();
  Timer? _timer;

  /// 連線中還沒到 0.8 秒：到時候一定再看一次。
  int? _recheck;
  var _typing = false;

  /// 正在推膠囊（離開推的狀態時把它的位置還回去）。
  var _pushing = false;

  /// 推膠囊或靠著膠囊時，因右側有「回到最新」按鈕放不下而改到膠囊左側。
  var _pushLeft = false;
  var _leanLeft = false;

  /// 寵物基準站位的量測鍵（不隨跳躍或旋轉位移，用於核對與「回到最新」按鈕的垂直位置）。
  final _bodyKey = GlobalKey(debugLabel: 'pet-body');

  /// 推膠囊時量好的位置（膠囊、輸入卡寬度或「回到最新」按鈕位置變了才重量）。
  ({int target, int room, bool leftSide, double pillWidth, double hostWidth, double? jumpRight})? _measured;

  // 畫面跟著螢幕的更新率走（Ticker：App 在背景、頁面看不到時自己停）。決定下一步的邏輯照網頁端的節奏（走一步
  // 0.08–0.2 秒），畫出來的位置在這一步的時間裡平滑地走過去，一步接一步連成一條線；音符、z、問號、搖、閃、跳一下
  // 都是連續的（原 CSS 使用 steps() 逐格跳動，此處改為依螢幕更新率連續補間）。
  // 沒有在動的時候停下來，不排幀；牠自己一層（_OwnLayer），每一幀只重畫這一小塊。
  late final Ticker _frames = createTicker((_) => _frame());

  /// 畫出來的位置：大的那一隻離原位多遠、膠囊被推開多遠（像素）。
  final _glide = _Glide();
  final _pillGlide = _Glide();

  /// 膠囊的位置要每一幀寫回去（推著、放回原位的路上）。
  var _pillMoving = false;
  var _loopFrom = 0;
  ({PetAct act, bool rest})? _loopOf;
  var _hopFrom = -100000;
  var _stretchFrom = -100000;

  // ---- 小號寵物 ----
  /// 排的隊（說完拜拜的到時候拿掉）。
  List<CrewMember> _line = const [];
  Timer? _crewTimer;

  /// 怎麼排（大的那一隻後面幾隻、膠囊前面幾隻）、膠囊前面第一隻的位置（膠囊在原位時），推膠囊時跟位置一起量。
  CrewFit? _fits;
  var _frontAt = 0.0;

  /// 這一趟推膠囊已經貼上膠囊了（之後中途重新對位也不收回小的）。
  var _arrived = false;

  /// 每一隻在哪一邊、排在大的那一隻後面（或膠囊前面）多遠（像素，補位時一步一步走上去）。
  final _spots = <String, ({bool front, double x})>{};

  /// 出來了的那幾隻：離自己原位多遠（像素，負的往左，畫的時候平滑地走過去）、哪一隻腳、什麼時候跳出來的。
  final _places = <String, _Glide>{};
  final _feet = <String, PetPose>{};
  final _jumps = <String, int>{};

  /// 上次畫的位置與姿勢：大的動了，小的跟著換腳。
  var _drawnOffset = 0;
  var _drawnPose = PetPose.base;

  // 大小（網頁端的 CSS 像素；電腦上乘 desktopPx）。
  var _px = 1.0;
  var _mobile = true;
  double get _mainScale => cliOf(widget.agent)?.mainPetScale ?? 1;
  double get _petWidth => (_mobile ? 32 : 38) * _px * _mainScale;
  double get _petHeight => (_mobile ? 20 : 24) * _px * _mainScale;
  double get _right => (_mobile ? 22 : 26) * _px;

  /// 走一步移幾個像素（差不多是圖上的一格）。
  double get _step => 2 * _px;

  /// 小號的一隻：圖的一格是 1.5 個像素（手機 1 個）；佔的寬度加上間隔。
  double get _helperWidth => (_mobile ? 16 : 24) * _px;
  double get _helperHeight => (_mobile ? 10 : 15) * _px;
  double get _crewSize => _helperWidth + _crewGap * _px;

  bool get _reduced => MediaQuery.maybeDisableAnimationsOf(context) ?? false;

  @override
  void initState() {
    super.initState();
    _typing = _hasText();
    widget.draft?.addListener(_drafted);
    widget.stage?._smashers.add(_smash);
    widget.stage?.jumpShown.addListener(_jumpChanged);
    _restaff(rebuild: false);
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _px = UiScale.touchOf(context) ? 1 : desktopPx;
    _mobile = UiScale.mobileOf(context);
    _measured = null;
    _glide.jump(_offset * _step);
  }

  @override
  void didUpdateWidget(Pet old) {
    super.didUpdateWidget(old);
    if (old.draft != widget.draft) {
      old.draft?.removeListener(_drafted);
      widget.draft?.addListener(_drafted);
    }
    if (old.stage != widget.stage) {
      old.stage?._smashers.remove(_smash);
      old.stage?.jumpShown.removeListener(_jumpChanged);
      widget.stage?._smashers.add(_smash);
      widget.stage?.jumpShown.addListener(_jumpChanged);
      _measured = null;
    }
    if (old.host != widget.host || old.sink != widget.sink) {
      _measured = null;
    }
    if (!listEquals(old.crew, widget.crew)) _restaff(rebuild: false);
    // 狀態變了馬上反應（不等這一段停完或休息完）；做完一輪（工作中 → 空下來）跳一下，從頭算一分鐘再睡。
    if (old.mood != widget.mood) {
      _moodAt = _now();
      if (widget.mood == PetMood.idle || widget.mood == PetMood.background) _idleSince = _now();
      if (old.mood == PetMood.working && widget.mood == PetMood.idle) _hop();
      _run();
    } else if ((!old.active && widget.active) ||
        old.stage != widget.stage ||
        old.host != widget.host ||
        old.sink != widget.sink) {
      _run();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _frames.dispose();
    _crewTimer?.cancel();
    widget.draft?.removeListener(_drafted);
    widget.stage?._smashers.remove(_smash);
    widget.stage?.jumpShown.removeListener(_jumpChanged);
    _release(now: true);
    super.dispose();
  }

  /// 小號寵物重新排隊：來了的排到最後面，子代理做完了的留在原位說拜拜，說完才離開（後面的再走上來補位）。
  /// 來了一隻、走了一隻：後面排得下幾隻、膠囊還能推多遠要重量（下一步就照新的排）。
  void _restaff({bool rebuild = true}) {
    _crewTimer?.cancel();
    final now = _now();
    final next = crewLine(_line, widget.crew, now);
    if (!identical(next, _line)) {
      _line = next;
      _measured = null;
      for (final id in [..._places.keys]) {
        if (!next.any((member) => member.id == id)) {
          _places.remove(id);
          _spots.remove(id);
          _feet.remove(id);
          _jumps.remove(id);
        }
      }
      if (rebuild && mounted) setState(() {});
    }
    final wait = crewWait(next, now);
    if (wait != null) _crewTimer = Timer(Duration(milliseconds: wait.ceil()), _restaff);
  }

  bool _hasText() => widget.draft?.value.text.trim().isNotEmpty ?? false;

  /// 輸入框從空的變成有字（或反過來）：馬上反應（唱歌、醒來）；清空了從頭算一分鐘再睡。
  void _drafted() {
    final now = _hasText();
    if (now == _typing) return;
    _typing = now;
    if (!now) _idleSince = _now();
    _run();
  }

  /// 「回到最新」按鈕顯示或收起時立即重算安全範圍，避免遮擋或殘留讓位。
  void _jumpChanged() {
    _measured = null;
    if (!mounted) return;
    _run();
    // 往上翻時膠囊同時改寫目前的動作、變寬，那一格畫完才量得到新的寬度：馬上再量一次，不等下一步。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _run();
    });
  }

  RenderBox? _box(GlobalKey? key) {
    final box = key?.currentContext?.findRenderObject();
    return box is RenderBox && box.attached && box.hasSize ? box : null;
  }

  /// 看得到的工作膠囊（剛打碎、藏起來的不算）。
  RenderBox? _pill() {
    final stage = widget.stage;
    if (stage == null || stage.pillHidden.value) return null;
    return _box(stage.pillKey);
  }

  /// 看得到的「后台在跑」膠囊。
  RenderBox? _backgroundPill() => _box(widget.stage?.backgroundKey);

  /// 「回到最新」按鈕可見且與寵物處於同一垂直區間時，傳回寵物右緣不得超過的安全 x（host 座標）；無衝突時為 null。
  double? _jumpRightLimit(RenderBox host) {
    final stage = widget.stage;
    if (stage == null || !stage.jumpShown.value) return null;
    final jump = _box(stage.jumpKey);
    if (jump == null) return null;
    final topLeft = host.globalToLocal(jump.localToGlobal(Offset.zero));
    final bottomRight = host.globalToLocal(jump.localToGlobal(jump.size.bottomRight(Offset.zero)));
    final self = _box(_bodyKey);
    final double petBottom;
    final double petTop;
    if (self != null) {
      petTop = host.globalToLocal(self.localToGlobal(Offset.zero)).dy - 14 * _px;
      petBottom = host.globalToLocal(self.localToGlobal(Offset(0, self.size.height))).dy;
    } else {
      petBottom = widget.sink * _px;
      petTop = petBottom - _petHeight - 14 * _px;
    }
    if (bottomRight.dy <= petTop || topLeft.dy >= petBottom) return null;
    return topLeft.dx - _jumpGap * _px;
  }

  /// 安全右界換算為寵物最大允許步數（不得超出卡片左緣）；無衝突時為 null。
  int? _safeRightOffset(RenderBox host, double? safeRight) {
    if (safeRight == null) return null;
    final homeRight = host.size.width - _right;
    final home = homeRight - _petWidth;
    final maxOffset = ((safeRight - homeRight) / _step).floor();
    final minOffset = ((-home) / _step).ceil();
    return math.max(minOffset, maxOffset);
  }

  /// 靠著膠囊時的目標步數與側邊：右側放得下時靠膠囊右緣（離兩步，往左斜）；若右側有「回到最新」按鈕放不下則改靠左緣（往右斜）。
  ({int target, bool leftSide})? _leanSpot(RenderBox pill) {
    final host = _box(widget.host);
    if (host == null) return null;
    final pillLeft = host.globalToLocal(pill.localToGlobal(Offset.zero)).dx;
    final pillRight = host.globalToLocal(pill.localToGlobal(Offset(pill.size.width, 0))).dx;
    final homeRight = host.size.width - _right;
    final home = homeRight - _petWidth;
    final rightTarget = ((pillRight - home) / _step).round() - 1 + 2;
    final safeRight = _jumpRightLimit(host);
    if (safeRight == null || homeRight + rightTarget * _step <= safeRight) {
      return (target: rightTarget, leftSide: false);
    }
    final leftTarget = ((pillLeft - _step - homeRight) / _step).round();
    final minOffset = ((-home) / _step).ceil();
    final maxOffset = ((safeRight - homeRight) / _step).floor();
    final clamped = leftTarget.clamp(minOffset, math.max(minOffset, maxOffset)).toInt();
    return (target: clamped, leftSide: true);
  }

  /// 走路的範圍：輸入卡寬度的四成（最多 300）扣掉自己。
  double _range() {
    final host = _box(widget.host);
    if (host == null) return 0;
    return (math.min(host.size.width * 0.4, 300 * _px) - _petWidth) / _step;
  }

  /// 膠囊在寵物的哪裡：右側放得下時貼著膠囊原位右緣（多疊一步），往右拉不超出卡片與「回到最新」安全界；
  /// 右側因「回到最新」按鈕放不下時改貼膠囊原位左緣，且膠囊右移不碰按鈕、寵物左移不超出卡片左緣。量不到時是 null。
  ({int target, int room, bool leftSide, double left, double pillWidth, double hostWidth, double? jumpRight})? _reach(
    int moved,
  ) {
    final host = _box(widget.host);
    final pill = _pill();
    final bar = _box(widget.stage?.barKey);
    if (host == null || pill == null || bar == null) return null;
    double x(RenderBox box, double at) => host.globalToLocal(box.localToGlobal(Offset(at, 0))).dx;
    final left = x(pill, 0);
    final right = x(pill, pill.size.width);
    final width = right - left;
    final pillLeft = left - moved * _step;
    final pillRight = right - moved * _step;
    final homeRight = host.size.width - _right;
    final home = homeRight - _petWidth;
    final barWidth = x(bar, bar.size.width) - x(bar, 0);
    final side = (((barWidth - width) / 2 - 24 * _px) / _step).floor();
    final safeRight = _jumpRightLimit(host);
    final rightTarget = ((pillRight - home) / _step).round() - 1;
    if (safeRight == null || homeRight + rightTarget * _step <= safeRight) {
      final rightEdge = safeRight == null ? host.size.width : math.min(host.size.width, safeRight);
      final edge = ((rightEdge - homeRight) / _step).floor();
      return (
        target: rightTarget,
        room: math.max(0, [_pushMax, side, edge - rightTarget].reduce(math.min)),
        leftSide: false,
        // 膠囊在原位時的左緣。
        left: pillLeft,
        pillWidth: pill.size.width,
        hostWidth: host.size.width,
        jumpRight: safeRight,
      );
    }
    final rawLeftTarget = ((pillLeft + _step - homeRight) / _step).round();
    final minOffset = ((-home) / _step).ceil();
    final maxOffset = ((safeRight - homeRight) / _step).floor();
    final leftTarget = rawLeftTarget.clamp(minOffset, math.max(minOffset, maxOffset)).toInt();
    final leftRoom = leftTarget - minOffset;
    final rightRoom = ((safeRight - pillRight) / _step).floor();
    final petRightRoom = maxOffset - leftTarget;
    return (
      target: leftTarget,
      room: math.max(0, [_pushMax, side, leftRoom, rightRoom, petRightRoom].reduce(math.min)),
      leftSide: true,
      left: pillLeft,
      pillWidth: pill.size.width,
      hostWidth: host.size.width,
      jumpRight: safeRight,
    );
  }

  /// 不推了：膠囊放回原位（平滑地滑回去；寵物拿掉時馬上放回）。
  void _release({bool now = false}) {
    if (_pushing) {
      if (now || _reduced) {
        _pillGlide.jump(0);
        _pillMoving = false;
        widget.stage?.dropPill(this);
      } else {
        _pillGlide.to(0, _now(), 200);
        _pillMoving = true;
        widget.stage?.dropPill(this, reset: false);
      }
    }
    _pushing = false;
    _push = null;
    _measured = null;
    _arrived = false;
  }

  /// 小號寵物怎麼排（都站在卡上緣平的那一段，扣掉圓角；若右側有「回到最新」按鈕則受其左緣限制，主寵物改至膠囊左側時
  /// 小號寵物全排在主寵物左側）；傳回膠囊還能推幾步。
  int _staff(
    ({int target, int room, bool leftSide, double left, double pillWidth, double hostWidth, double? jumpRight}) reached,
  ) {
    final homeRight = reached.hostWidth - _right;
    final home = homeRight - _petWidth;
    final kept = _arrived && _pushLeft == reached.leftSide ? _fits : null;
    if (reached.leftSide) {
      _frontAt = 0;
      final leftSpace = math.max(0.0, (home + reached.target * _step - _corner) / _step);
      final fits = _fits = crewFit(_line.length, leftSpace, 0, _crewSize / _step, reached.room, kept);
      return fits.room;
    }
    _frontAt = reached.left + _crewTouch * _px - homeRight;
    final rightBound = reached.jumpRight == null
        ? reached.hostWidth - _corner
        : math.min(reached.hostWidth - _corner, reached.jumpRight!);
    final backSpace = math.max(0.0, (rightBound - (homeRight + reached.target * _step)) / _step);
    final fits = _fits = crewFit(
      _line.length,
      backSpace,
      (reached.left + (_crewTouch + _crewGap) * _px - _corner) / _step,
      _crewSize / _step,
      reached.room,
      kept,
    );
    return fits.room;
  }

  /// 小號寵物：大的那一隻貼著膠囊推的時候排在牠後面（右邊）一起推，後面排不下的到膠囊前面（左邊）拉著它；
  /// 一隻一格，跟著前傾、後仰，大的動了就跟著換腳。還在走過去時不出來，貼上了才跳出來；換到另一邊時也跳一下。
  /// 前面那一隻說完拜拜走了，後面的一步一步走上來補位。說拜拜的那一隻大的還在推就跟著隊伍走，不推了就停在
  /// 原處；本來沒出來的就不出來了。
  void _paintCrew(int span) {
    final moved = _offset != _drawnOffset || _pose != _drawnPose;
    _drawnOffset = _offset;
    _drawnPose = _pose;
    final back = _fits?.back ?? 0;
    final placed = back + (_fits?.front ?? 0);
    final now = _now();
    for (final (index, member) in _line.indexed) {
      final id = member.id;
      final bye = member.byeAt != null;
      final out = _places.containsKey(id);
      if (bye ? !out : !_arrived || index >= placed) {
        _places.remove(id);
        _spots.remove(id);
        continue;
      }
      // 後面的照大的那一隻排（主寵物在膠囊左側時排在主寵物左邊），前面的照膠囊排（拉著它的左緣，一隻接一隻往左）。
      final front = !_pushLeft && index >= back;
      final slot = _pushLeft
          ? -_petWidth - _crewGap * _px - index * _crewSize
          : front
          ? _frontAt - (index - back) * _crewSize
          : (index + 1) * _crewSize;
      final spot = _spots[id];
      final turned = spot != null && spot.front != front;
      final at = spot == null || turned ? slot : spot.x;
      final x = bye ? at : at + (slot - at).sign * math.min(_crewStride * _px, (slot - at).abs());
      _spots[id] = (front: front, x: x);
      if (bye && !_arrived) continue;
      if (!bye) _feet[id] = (moved || x != at) && _feet[id] != PetPose.step ? PetPose.step : PetPose.base;
      final place = (front ? (_push?.pill ?? 0) : _offset) * _step + x;
      final glide = _places[id];
      // 剛出來、換邊（跳過去）的直接到位；其他的在這一步的時間裡走過去。
      if (glide == null || turned || _reduced) {
        (_places[id] ??= _Glide()).jump(place);
      } else {
        glide.to(place, now, span);
      }
      if (!out || turned) _jumps[id] = now;
    }
  }

  void _schedule(int? wait) {
    _timer?.cancel();
    final recheck = _recheck;
    final next = recheck == null ? wait : math.min(wait ?? recheck, recheck);
    _timer = next == null ? null : Timer(Duration(milliseconds: math.max(0, next)), _run);
  }

  void _later() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 700), _run);
  }

  void _run() {
    _timer?.cancel();
    if (!mounted) return;
    final now = _now();
    // 剛開始連線（打開會話、切過來）通常一下子就連上：過 0.8 秒還沒連上才閃，不然照原本的樣子。
    final early = widget.mood == PetMood.connecting && now - _moodAt < _connectAfter;
    _recheck = early ? _connectAfter - (now - _moodAt) : null;
    final mood = early ? PetMood.idle : widget.mood;
    final pill = switch (mood) {
      PetMood.working => _pill(),
      PetMood.background => _backgroundPill(),
      _ => null,
    };
    final plan = petPlan(mood, typing: _typing, idleFor: now - _idleSince, pill: pill != null);
    if (plan != PetPlan.push) {
      _release();
      _dir = 0;
      _pushLeft = false;
    }
    if (plan != PetPlan.lean) _leanLeft = false;
    final host = _box(widget.host);
    final safeRight = host == null ? null : _jumpRightLimit(host);
    final safeMax = host == null ? null : _safeRightOffset(host, safeRight);
    final minLeft = safeMax != null && safeMax < 0 ? -safeMax : 0;
    // 空著的時候算好什麼時候睡著，不必一直走到那一步。
    final sleepIn = plan == PetPlan.walk ? _idleSince + petSleepAfter - now : null;
    if (_reduced) {
      // 不動：只照狀態換樣子（問號、z、音符、连接中照樣有，只是不飄），到時候照樣睡著；
      // 有「回到最新」按鈕擋路時照一般模式挑安全側並瞬間到位，長膠囊右側放不下時改至左側，不壓在膠囊右端。
      var nextOffset = 0;
      if (safeMax != null && safeMax < 0) {
        nextOffset = safeMax;
        if (plan == PetPlan.push) {
          final reached = _reach(0);
          if (reached != null && reached.leftSide) nextOffset = reached.target;
        } else if (plan == PetPlan.lean && pill != null) {
          final spot = _leanSpot(pill);
          if (spot != null && spot.leftSide) nextOffset = spot.target;
        }
      }
      _offset = nextOffset;
      _pose = plan == PetPlan.sleep
          ? PetPose.rest
          : plan == PetPlan.sing
          ? PetPose.sit
          : PetPose.base;
      _act = _stillActs[plan] ?? PetAct.none;
      _paint();
      return _schedule(sleepIn == null ? null : math.max(0, sleepIn));
    }
    if (!widget.active) return _later();
    if (plan == PetPlan.connect || plan == PetPlan.sleep) {
      var moved = false;
      if (safeMax != null && _offset > safeMax) {
        _offset = safeMax;
        moved = true;
      }
      _pose = plan == PetPlan.sleep ? PetPose.rest : PetPose.base;
      _act = plan == PetPlan.sleep ? PetAct.sleep : PetAct.connect;
      _paint(moved ? 160 : 0);
      return _schedule(null);
    }
    if (plan == PetPlan.sing) {
      var moved = false;
      if (safeMax != null && _offset > safeMax) {
        _offset = safeMax;
        moved = true;
      }
      // 從睡著被叫醒：先伸個懶腰（舉起手、往上伸一下）再坐下來唱。
      if (_act == PetAct.sleep) {
        _pose = PetPose.hello;
        _act = PetAct.none;
        _stretchFrom = now;
        _paint(moved ? 160 : 0);
        return _schedule(640);
      }
      _pose = PetPose.sit;
      _act = PetAct.sing;
      _paint(moved ? 160 : 0);
      return _schedule(null);
    }
    if (plan == PetPlan.push) {
      final stage = widget.stage!;
      if (!_pushing) {
        // 從膠囊現在的位置接著推（當成它在原位的話，量到的位置差了推開的那一截）。
        _pushing = true;
        stage.takePill(this);
        _push = pushStart(_offset, (stage.pillShift.value / _step).round());
        _pillGlide.jump(stage.pillShift.value);
        _measured = null;
      }
      final kept = _measured;
      var switchedSide = false;
      if (kept == null ||
          kept.pillWidth != pill!.size.width ||
          kept.hostWidth != host?.size.width ||
          kept.jumpRight != safeRight) {
        final reached = _reach(_push!.pill);
        if (reached == null) return _later();
        switchedSide = _pushLeft != reached.leftSide;
        if (switchedSide) _spots.clear();
        // 小號寵物排在哪一邊，那一邊膠囊就推不了那麼遠。
        final room = _staff(reached);
        _pushLeft = reached.leftSide;
        _measured = (
          target: reached.target,
          room: room,
          leftSide: reached.leftSide,
          pillWidth: reached.pillWidth,
          hostWidth: reached.hostWidth,
          jumpRight: reached.jumpRight,
        );
      }
      final measured = _measured!;
      var cur = _push!;
      var jumpEvade = false;
      // 因「回到最新」按鈕切到膠囊左側，或原位正踩在按鈕上：立即移至安全側，不在按鈕上逗留或緩慢穿過膠囊。
      if (switchedSide || (measured.leftSide && cur.pet > measured.target + cur.pill)) {
        final clampedPill = cur.pill.clamp(-measured.room, measured.room).toInt();
        cur = cur.copyWith(pet: measured.target + clampedPill, pill: clampedPill);
        jumpEvade = true;
      } else if (kept != null && _arrived && kept.pillWidth != measured.pillWidth && kept.target != measured.target) {
        // 膠囊的字變長、變短（往上翻時改寫目前的動作）：牠貼著膠囊的邊，跟著一起移過去；一步一步走的話會被膠囊蓋住好幾秒。
        final clampedPill = cur.pill.clamp(-measured.room, measured.room).toInt();
        final pet = cur.pet + measured.target - kept.target + clampedPill - cur.pill;
        cur = cur.copyWith(pet: safeMax == null ? pet : math.min(pet, safeMax), pill: clampedPill);
        jumpEvade = true;
      } else if (safeMax != null && cur.pet > safeMax) {
        cur = cur.copyWith(pet: safeMax);
        jumpEvade = true;
      }
      final before = _push!.pill;
      final next = pushTick(cur, measured.target, measured.room, _rand);
      final push = _push = next.state;
      _offset = push.pet;
      _pose = push.pose;
      _act = next.act;
      if (_act == PetAct.push) _arrived = true;
      // 往哪邊使勁：往左移為 -1、往右移為 1（停一下時照剛才的）。
      if (push.pill != before) _dir = push.pill < before ? -1 : 1;
      if (_act != PetAct.push) _dir = 0;
      if (push.pill != before) {
        _pillGlide.to(push.pill * _step, now, jumpEvade ? 160 : next.wait);
        _pillMoving = true;
      }
      _paint(jumpEvade ? 160 : next.wait);
      return _schedule(next.wait);
    }
    if (plan == PetPlan.lean) {
      // 靠著時身體往膠囊那邊斜，站得離它一兩格，斜過去剛好碰到；趕過去一次走兩格。
      // 若右側被「回到最新」按鈕擋住則改靠左側，切邊或原位壓到按鈕時立即滑至安全位。
      final spot = _leanSpot(pill!);
      if (spot == null) return _later();
      final switchedSide = _leanLeft != spot.leftSide;
      _leanLeft = spot.leftSide;
      if (switchedSide || (safeMax != null && _offset > safeMax)) {
        _offset = spot.target;
        _pose = PetPose.base;
        _act = PetAct.lean;
        _paint(160);
        return _schedule(null);
      }
      final next = leanTick(_offset, spot.target, _pose);
      _offset = next.pet;
      _pose = next.pose;
      _act = next.act;
      _paint(next.wait ?? 0);
      return _schedule(next.wait);
    }
    // 走路（空著、工作中看不到膠囊、等你時揮手）：只在右邊那一段走；右側有「回到最新」按鈕時讓出 minLeft 步。
    final wasInJump = safeMax != null && _offset > safeMax;
    final walkRange = math.max(0.0, _range() - minLeft);
    _walk = _walk.copyWith(x: math.max(0, -_offset - minLeft));
    final next = petTick(
      _walk,
      plan == PetPlan.ask
          ? PetMood.asking
          : plan == PetPlan.run
          ? PetMood.working
          : PetMood.idle,
      walkRange,
      _rand,
    );
    _walk = next.state;
    _offset = -(_walk.x + minLeft);
    _pose = _walk.pose;
    _act = plan == PetPlan.ask ? PetAct.ask : PetAct.none;
    _paint(wasInJump ? math.min(next.wait, 160) : next.wait);
    _schedule(math.max(0, math.min(next.wait, sleepIn ?? next.wait)));
  }

  /// 這一步定了：位置在 [span] 毫秒裡走過去（下一步的時間；停一下、休息時位置沒變），開始或停下每一幀的畫面。
  void _paint([int span = 0]) {
    if (!mounted) return;
    final now = _now();
    final glide = math.min(span, 300);
    if (_reduced) {
      _glide.jump(_offset * _step);
    } else {
      _glide.to(_offset * _step, now, glide);
    }
    _paintCrew(glide);
    final loop = (act: _act, rest: _pose == PetPose.rest);
    if (loop != _loopOf) {
      _loopOf = loop;
      _loopFrom = now;
    }
    setState(() {});
    _kick();
  }

  /// 有在動（位置還在走、膠囊還在滑、音符與 z 在飄、搖、閃、跳）就每一幀畫，不然停下來。
  bool _animating(int now) =>
      !_reduced &&
      (_glide.moving(now) ||
          _pillMoving ||
          _pose == PetPose.rest ||
          _act == PetAct.sing ||
          _act == PetAct.ask ||
          _act == PetAct.connect ||
          now - _hopFrom < 420 ||
          now - _stretchFrom < 640 ||
          _places.values.any((glide) => glide.moving(now)) ||
          _jumps.values.any((at) => now - at < 300) ||
          _line.any((member) => member.byeAt != null && _places.containsKey(member.id) && now - member.byeAt! < 1500));

  void _kick() {
    if (!mounted) return;
    if (widget.active && _animating(_now())) {
      if (!_frames.isActive) _frames.start();
    } else if (_frames.isActive) {
      _frames.stop();
    }
  }

  void _frame() {
    if (!mounted) return;
    final now = _now();
    final stage = widget.stage;
    if (_pillMoving && stage != null) {
      // 膠囊拿掉了（CLI 停下來）就不寫：下一顆從原位開始。
      if (stage.pillKey.currentContext != null) stage.pillShift.value = _pillGlide.at(now);
      if (!_pillGlide.moving(now)) _pillMoving = false;
    }
    setState(() {});
    if (!widget.active || !_animating(now)) _frames.stop();
  }

  /// 跳一下（點牠、做完一輪、打碎膠囊時）。
  void _hop() {
    if (_reduced) return;
    _hopFrom = _now();
    _paint();
  }

  /// 按了停止鍵：跳起來把工作膠囊打碎（碎片往兩邊飛、掉下去，淡掉），膠囊本身先藏起來。
  void _smash() {
    if (!mounted || !widget.active) return;
    final pill = _pill();
    _hop();
    if (pill == null || _reduced) return;
    // 位置現在就記下來、膠囊先藏起來：CLI 一停下來膠囊馬上就不見了，等跳到最高點再量就量不到。
    final overlay = Overlay.maybeOf(context);
    final layer = overlay?.context.findRenderObject();
    if (overlay == null || layer is! RenderBox) return;
    final rect = Rect.fromPoints(
      layer.globalToLocal(pill.localToGlobal(Offset.zero)),
      layer.globalToLocal(pill.localToGlobal(pill.size.bottomRight(Offset.zero))),
    );
    if (rect.width <= 0) return;
    widget.stage?.hidePill();
    _pose = PetPose.hello;
    _paint();
    Timer(const Duration(milliseconds: 190), () {
      if (!mounted) return;
      final c = TapTheme.colorsOf(context);
      late final OverlayEntry entry;
      entry = OverlayEntry(
        builder: (context) => _Shards(
          rect: rect,
          border: mix(c.brand, 0.22, c.border),
          fill: mix(c.brand, 0.08, c.bg),
          random: _random,
          onDone: () => entry.remove(),
        ),
      );
      overlay.insert(entry);
      _pose = PetPose.base;
      _paint();
    });
  }

  // ---- 只用 CSS 的那些樣子：網頁端一格一格跳，這裡照時間算出連續的值 ----

  /// 冒出來往上飄的 z、音符（`pet-z`：往右上飄、先亮再淡）。
  ({double dx, double dy, double opacity}) _float(int period, int now) {
    if (_reduced) return (dx: 0, dy: 0, opacity: 1);
    final q = ((now - _loopFrom) % period) / period;
    return (dx: 4 * q * _px, dy: -10 * q * _px, opacity: q < 0.25 ? q / 0.25 : 1 - (q - 0.25) / 0.75);
  }

  /// 來回一趟（0 → 1 → 0，兩頭放慢）：左右搖、問號上下晃、一閃一閃。網頁端是前半段、後半段兩個值。
  double _swing(int period, int now) =>
      _reduced ? 0 : (1 - math.cos(2 * math.pi * ((now - _loopFrom) % period) / period)) / 2;

  /// 跳一下、伸懶腰的進度（0 到 1），沒在做時是 null。
  double? _burst(int from, int duration, int now) {
    if (now - from >= duration || now < from) return null;
    return (now - from) / duration;
  }

  /// 0 → 1（45%）→ 0：往上時愈來愈慢、落下時愈來愈快，像真的跳起來。
  double _peak(double p) =>
      p <= 0.45 ? Curves.easeOut.transform(p / 0.45) : 1 - Curves.easeIn.transform((p - 0.45) / 0.55);

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final now = _now();
    final cli = cliOf(widget.agent) ?? cliOf('claude');
    final mascot = Mascot.named(cli?.mascot);
    final accent = cli?.pixelAccent?.$1 ?? c.brand;
    final width = _petWidth;
    final height = _petHeight;
    // 以腳底為軸：推的時候前傾、後仰（左側推拉方向對稱），靠著（右側往左斜、左側往右斜）、唱歌時左右搖。
    final degrees = switch (_act) {
      PetAct.push when _dir == -1 => _pushLeft ? -6.0 : -8.0,
      PetAct.push when _dir == 1 => _pushLeft ? 8.0 : 6.0,
      PetAct.lean => _leanLeft ? 14.0 : -14.0,
      PetAct.sing => -5 + 10 * _swing(1200, now),
      _ => 0.0,
    };
    final hop = _burst(_hopFrom, 420, now);
    final stretch = _burst(_stretchFrom, 640, now);
    final opacity = _act == PetAct.connect ? 1 - 0.7 * _swing(1000, now) : 1.0;
    final pose = switch (_pose) {
      PetPose.base => null,
      PetPose.step => MascotPose.step,
      PetPose.blink => MascotPose.blink,
      PetPose.rest => MascotPose.rest,
      PetPose.hello => MascotPose.hello,
      PetPose.sit => MascotPose.sit,
    };
    Widget glyph(_Glyph shape, double size, double height, double left, double top, {double dx = 0, double dy = 0}) =>
        Positioned(
          left: left + dx,
          top: top + dy,
          width: size,
          height: height,
          child: CustomPaint(painter: _GlyphPainter(shape, accent)),
        );
    final children = <Widget>[
      MascotView(
        mascot,
        pose: pose,
        width: width,
        height: height,
        fit: BoxFit.contain,
        alignment: Alignment.bottomCenter,
      ),
    ];
    // 休息時的 z、唱歌時的音符：從頭的右上冒出來，往上飄；問號在頭正上方上下晃。
    if (_pose == PetPose.rest) {
      final f = _float(1800, now);
      children.add(
        Positioned.fill(
          child: Opacity(
            opacity: f.opacity,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                glyph(
                  _Glyph.z,
                  6 * _px,
                  6 * _px,
                  width + 3 * _px - 6 * _px,
                  height * 0.38 - 6 * _px,
                  dx: f.dx,
                  dy: f.dy,
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (_act == PetAct.sing) {
      final f = _float(1600, now);
      children.add(
        Positioned.fill(
          child: Opacity(
            opacity: f.opacity,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                glyph(
                  _Glyph.note,
                  8 * _px,
                  8 * _px,
                  width + 4 * _px - 8 * _px,
                  height * 0.38 - 8 * _px,
                  dx: f.dx,
                  dy: f.dy,
                ),
              ],
            ),
          ),
        ),
      );
    }
    if (_act == PetAct.ask) {
      children.add(
        glyph(_Glyph.ask, 8 * _px, 12 * _px, width / 2 - 4 * _px, -2 * _px - 12 * _px, dy: -2 * _px * _swing(900, now)),
      );
    }
    if (_act == PetAct.connect) {
      // 在頭上（像牠在說話）：旁邊常常就是工作膠囊，放在左邊會疊在膠囊的字上。
      children.add(
        Positioned(
          left: -80,
          right: -80,
          bottom: height + 4,
          child: Center(
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
              decoration: BoxDecoration(
                color: c.surface,
                border: Border.all(color: c.border),
                borderRadius: BorderRadius.circular(TapSizes.radiusPill),
              ),
              child: Text('连接中…', style: TapText.sans(10.2143, height: 15.3, color: c.mutedFg)),
            ),
          ),
        ),
      );
    }
    Widget body = SizedBox(
      width: width,
      height: height,
      child: Stack(clipBehavior: Clip.none, children: children),
    );
    // 套的順序跟 CSS 一樣：rotate、scale（伸懶腰），最後才是 transform（跳一下），都以腳底為軸。
    if (hop != null) body = Transform.translate(offset: Offset(0, -7 * _peak(hop)), child: body);
    if (stretch != null) {
      final k = _peak(stretch);
      body = Transform(
        alignment: Alignment.bottomCenter,
        transform: Matrix4.diagonal3Values(1 + 0.04 * k, 1 + 0.3 * k, 1),
        child: body,
      );
    }
    if (degrees != 0) {
      body = Transform.rotate(angle: degrees * math.pi / 180, alignment: Alignment.bottomCenter, child: body);
    }
    if (opacity != 1) body = Opacity(opacity: opacity, child: body);
    // 小號的跟著前傾、後仰（不跟著跳、不閃）。
    final lean = switch (_act) {
      PetAct.push when _dir == -1 => _pushLeft ? -6.0 : -8.0,
      PetAct.push when _dir == 1 => _pushLeft ? 8.0 : 6.0,
      PetAct.lean => _leanLeft ? 14.0 : -14.0,
      _ => 0.0,
    };
    final helpers = [
      for (final member in _line)
        if (_places.containsKey(member.id)) _helper(member, mascot, c, now, lean),
    ];
    return _OwnLayer(
      child: CompositedTransformFollower(
        link: widget.link,
        // 牠站的那張卡還沒畫出來（例如工作小卡換上的那一格）時不畫，不落在畫面左上角。
        showWhenUnlinked: false,
        targetAnchor: Alignment.topRight,
        followerAnchor: Alignment.bottomRight,
        // 腳踩在那張卡的邊上（輸入卡多踩進去 2、工作小卡 1）；走路、推膠囊時往左移。
        offset: Offset(-_right + _glide.at(now), widget.sink * _px),
        child: ExcludeSemantics(
          // 輸入權在另一台時跟輸入卡一起變淡、點不到（輸入區整塊是 inert）。
          child: IgnorePointer(
            ignoring: widget.faded,
            child: AnimatedOpacity(
              opacity: widget.faded ? 0.32 : 1,
              duration: TapMotion.panel,
              curve: tapEase,
              child: Listener(
                behavior: HitTestBehavior.opaque,
                // 點牠跳一下（睡著的也叫醒）；不搶輸入框的焦點。
                onPointerDown: (_) {
                  _hop();
                  _idleSince = _now();
                  _run();
                },
                child: SizedBox(
                  key: _bodyKey,
                  width: width,
                  height: height,
                  child: Stack(clipBehavior: Clip.none, children: [body, ...helpers]),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// 一隻小號寵物：排在自己原位（跟大的那一隻一樣靠右）往左 [_places] 那麼遠，腳踩進卡上緣 1；出來、換邊時從上面
  /// 落下來（三格）。子代理做完了：站直、揮手（打招呼那張與原本那張輪流）三下，頭上寫「拜拜」，再跳一下淡掉。
  Widget _helper(CrewMember member, Mascot mascot, TapColors c, int now, double lean) {
    final id = member.id;
    final width = _helperWidth;
    final height = _helperHeight;
    var dy = 0.0;
    var opacity = 1.0;
    final jump = now - (_jumps[id] ?? -100000);
    if (jump >= 0 && jump < 300 && !_reduced) {
      final k = Curves.easeOut.transform(jump / 300);
      dy = -6 * (1 - k);
      opacity = k;
    }
    var pose = _feet[id] == PetPose.step ? MascotPose.step : null;
    var turn = lean;
    Widget? bubble;
    final byeAt = member.byeAt?.toInt();
    if (byeAt != null) {
      turn = 0;
      pose = null;
      final spent = now - byeAt;
      if (!_reduced) {
        if (spent < 1050) {
          if (spent % 350 < 175) pose = MascotPose.hello;
        } else {
          final k = Curves.easeIn.transform(((spent - 1050) / 450).clamp(0.0, 1.0));
          dy = -8 * k;
          opacity = 1 - k;
        }
      }
      bubble = Positioned(
        left: -40,
        right: -40,
        bottom: height + 3,
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 5),
            decoration: BoxDecoration(
              color: c.surface,
              border: Border.all(color: c.border),
              borderRadius: BorderRadius.circular(TapSizes.radiusPill),
            ),
            child: Text('拜拜', style: TapText.sans(9.2857, height: 13.9, color: c.mutedFg)),
          ),
        ),
      );
    }
    Widget art = SizedBox(
      width: width,
      height: height,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          MascotView(
            mascot,
            pose: pose,
            width: width,
            height: height,
            fit: BoxFit.contain,
            alignment: Alignment.bottomCenter,
          ),
          ?bubble,
        ],
      ),
    );
    if (dy != 0) art = Transform.translate(offset: Offset(0, dy), child: art);
    if (turn != 0) art = Transform.rotate(angle: turn * math.pi / 180, alignment: Alignment.bottomCenter, child: art);
    if (opacity != 1) art = Opacity(opacity: opacity.clamp(0.0, 1.0), child: art);
    return Positioned(
      left: _petWidth - width + _places[id]!.at(now) - _glide.at(now),
      top: _petHeight - _px - height,
      width: width,
      height: height,
      child: IgnorePointer(child: art),
    );
  }
}

/// 從一個值平滑地走到下一個值：邏輯每一步給新的目標，畫面在這一步的時間裡等速走過去；下一步從現在畫到的地方
/// 接著走，一步接一步連成一條線。
class _Glide {
  var _from = 0.0;
  var _to = 0.0;
  var _start = 0;
  var _span = 0;

  double at(int now) {
    if (_span <= 0 || now >= _start + _span) return _to;
    if (now <= _start) return _from;
    return _from + (_to - _from) * (now - _start) / _span;
  }

  bool moving(int now) => _span > 0 && now < _start + _span && _from != _to;

  void to(double value, int now, int span) {
    if (value == _to) return;
    _from = at(now);
    _to = value;
    _start = now;
    _span = span;
  }

  void jump(double value) {
    _from = _to = value;
    _span = 0;
  }
}

/// 寵物自己一層（重畫的邊界）：牠每一步只重畫這一層，不連帶重畫整個會話畫面。不能直接用 RepaintBoundary：
/// 牠的框在會話畫面的左上角（畫在 CompositedTransformFollower 跟著的地方），RepaintBoundary 點的位置不在框裡就
/// 不往下問，點不到寵物。
class _OwnLayer extends SingleChildRenderObjectWidget {
  const _OwnLayer({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderOwnLayer();
}

class _RenderOwnLayer extends RenderProxyBox {
  @override
  bool get isRepaintBoundary => true;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) => hitTestChildren(result, position: position);
}

/// 像素圖示（頭上的 z、音符、問號）：一格一格的方塊，照 CLI 的像素色畫。
enum _Glyph {
  // 4×4
  z(4, 4, [(0, 0, 4, 1), (2, 1, 1, 1), (1, 2, 1, 1), (0, 3, 4, 1)]),
  // 5×5
  note(5, 5, [(2, 0, 1, 5), (3, 0, 1, 1), (4, 1, 1, 1), (0, 3, 2, 2)]),
  // 4×6
  ask(4, 6, [(1, 0, 2, 1), (0, 1, 1, 1), (3, 1, 1, 2), (2, 3, 1, 1), (2, 5, 1, 1)]);

  const _Glyph(this.width, this.height, this.cells);

  final int width;
  final int height;
  final List<(int, int, int, int)> cells;
}

class _GlyphPainter extends CustomPainter {
  _GlyphPainter(this.glyph, this.color);

  final _Glyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    // 照 contain 放進框裡、置中。
    final scale = math.min(size.width / glyph.width, size.height / glyph.height);
    final left = (size.width - glyph.width * scale) / 2;
    final top = (size.height - glyph.height * scale) / 2;
    final paint = Paint()
      ..color = color
      ..isAntiAlias = false;
    for (final (x, y, w, h) in glyph.cells) {
      canvas.drawRect(Rect.fromLTWH(left + x * scale, top + y * scale, w * scale, h * scale), paint);
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter old) => old.glyph != glyph || old.color != color;
}

/// 把工作膠囊打碎：照按停止那一刻它的位置蓋一層碎片（4×3 塊，跟膠囊同樣的底色與邊），一塊一塊往外飛、
/// 往下掉、淡掉（網頁端 `steps(12, jump-end)` 一格一格，這裡連續地動）；0.7 秒後整層拿掉。
class _Shards extends StatefulWidget {
  const _Shards({
    required this.rect,
    required this.border,
    required this.fill,
    required this.random,
    required this.onDone,
  });

  final Rect rect;
  final Color border;
  final Color fill;
  final math.Random random;
  final VoidCallback onDone;

  @override
  State<_Shards> createState() => _ShardsState();
}

class _ShardsState extends State<_Shards> with SingleTickerProviderStateMixin {
  static const _columns = 4;
  static const _rows = 3;
  late final _run = AnimationController(vsync: this, duration: const Duration(milliseconds: 700))..forward();
  late final List<({double away, double up, double down, double spin})> _pieces = [
    for (var index = 0; index < _columns * _rows; index++)
      (
        away: (index % _columns - (_columns - 1) / 2) * (18 + widget.random.nextDouble() * 14),
        up: -10 - widget.random.nextDouble() * 14,
        down: 26 + widget.random.nextDouble() * 22,
        spin: (widget.random.nextDouble() - 0.5) * 120,
      ),
  ];
  Timer? _done;

  @override
  void initState() {
    super.initState();
    _done = Timer(const Duration(milliseconds: 760), widget.onDone);
  }

  @override
  void dispose() {
    _done?.cancel();
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final rect = widget.rect;
    final cellWidth = rect.width / _columns;
    final cellHeight = rect.height / _rows;
    return Positioned.fromRect(
      rect: rect,
      child: IgnorePointer(
        child: AnimatedBuilder(
          animation: _run,
          builder: (context, _) {
            // 網頁端 steps(12) 一格一格；這裡連續地飛：往外、往上時愈來愈慢，掉下去時愈來愈快。
            final t = _run.value;
            return Stack(
              clipBehavior: Clip.none,
              children: [
                for (final (index, piece) in _pieces.indexed)
                  () {
                    // 0 → 35%：往外、往上飛，轉一半；35% → 100%：往下掉、轉完、淡掉。
                    final double dx, dy, turn, opacity;
                    if (t <= 0.35) {
                      final k = Curves.easeOut.transform(t / 0.35);
                      dx = piece.away * 0.6 * k;
                      dy = piece.up * k;
                      turn = piece.spin * 0.5 * k;
                      opacity = 1;
                    } else {
                      final k = Curves.easeIn.transform((t - 0.35) / 0.65);
                      dx = piece.away * 0.6 + (piece.away - piece.away * 0.6) * k;
                      dy = piece.up + (piece.down - piece.up) * k;
                      turn = piece.spin * 0.5 + piece.spin * 0.5 * k;
                      opacity = 1 - k;
                    }
                    return Positioned(
                      left: (index % _columns) * cellWidth,
                      top: (index ~/ _columns) * cellHeight,
                      width: cellWidth,
                      height: cellHeight,
                      child: Opacity(
                        opacity: opacity.clamp(0.0, 1.0),
                        child: Transform.translate(
                          offset: Offset(dx, dy),
                          child: Transform.rotate(
                            angle: turn * math.pi / 180,
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: widget.fill,
                                border: Border.all(color: widget.border),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  }(),
              ],
            );
          },
        ),
      ),
    );
  }
}
