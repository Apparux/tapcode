// 螢幕鍵盤上方的一列：右邊一顆「完成」（打勾），點了收起鍵盤。網頁端在 iPhone 的 Safari 裡，鍵盤上方有系統給的
// 那一列（候選字旁邊的勾）；原生輸入框沒有這一列，因此自行補上以提供收起鍵盤的入口。
// 這一列算成鍵盤的一部分：底下的頁面看到的鍵盤高度（MediaQuery 的 viewInsets）加上它的高，排法跟網頁端一樣
// 「鍵盤上面」就是這一列上面。只在觸控的原生平台、鍵盤開著時出現；網頁版由瀏覽器自己給。
// 鍵盤是平台元件自己的（右側欄網頁框裡的輸入框，見 [ForeignKeyboard]）時不出現：WKWebView 的鍵盤上方有自己的「完成」
// 那一列，App 這一列點了也收不起（Flutter 的 unfocus 管不到網頁裡的輸入框）。
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart' show TextInputClient;
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'icon.dart';
import 'key_focus.dart';

/// 這一列的高。
const keyboardBarHeight = 36.0;

/// 原生 [KeyboardBar] 左側可注入的單個快捷操作膠囊（例如 `/ 命令`、`@`、`历史`、`粘贴`、`全屏`、`↵ 换行`）。
@immutable
class KeyboardBarAction {
  const KeyboardBarAction({
    required this.id,
    required this.label,
    required this.onTap,
    this.icon,
    this.shortLabel,
    this.enabled = true,
    this.active = false,
  });

  /// 穩定識別碼。
  final String id;

  /// 完整無障礙名稱。
  final String label;

  /// 膠囊上顯示的短字（為 null 時僅顯示 [icon]）。
  final String? shortLabel;

  /// 可選圖示。
  final TapIcon? icon;

  /// 點擊動作（執行於 TextFieldTapRegion 內，不中斷輸入框焦點）。
  final VoidCallback onTap;

  /// 是否可點擊。
  final bool enabled;

  /// 是否高亮（例如全屏撰寫已啟用）。
  final bool active;
}

/// 宣告式作用域：當 [active] 為 true 且 [actions] 非空時，向頂層 [KeyboardBar] 註冊左側快捷操作，
/// 停用或卸載時自動收回，避免多個輸入區互相覆蓋。
class KeyboardBarScope extends StatefulWidget {
  const KeyboardBarScope({super.key, required this.actions, this.active = true, required this.child});

  final List<KeyboardBarAction> actions;
  final bool active;
  final Widget child;

  @override
  State<KeyboardBarScope> createState() => _KeyboardBarScopeState();
}

class _KeyboardBarScopeState extends State<KeyboardBarScope> {
  final _owner = Object();

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(KeyboardBarScope old) {
    super.didUpdateWidget(old);
    if (old.active != widget.active || !listEquals(old.actions, widget.actions)) {
      _sync();
    }
  }

  @override
  void dispose() {
    KeyboardBar.clearActions(_owner);
    super.dispose();
  }

  void _sync() {
    if (widget.active && widget.actions.isNotEmpty) {
      KeyboardBar.setActions(_owner, widget.actions);
    } else {
      KeyboardBar.clearActions(_owner);
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// 裡面的輸入由平台的元件自己接（右側欄「文件」的網頁框，ui/web_frame.dart）。
///
/// iOS 的引擎只在「App 的輸入框失去第一回應者、平台視圖接著拿到」時通知 Flutter（viewFocused，焦點移到 UiKitView 自己的
/// FocusNode，也就是這一塊裡面）；直接點網頁裡的輸入框時不通知（FlutterEngine.mm 寫明的限制）。所以 [KeyboardBar] 另外
/// 照「鍵盤升起時焦點在不在 App 自己的輸入元件上」判斷。
class ForeignKeyboard extends StatelessWidget {
  const ForeignKeyboard({super.key, required this.child});

  final Widget child;

  /// 現在的焦點在不在某個 [ForeignKeyboard] 裡面。
  static bool get focused => _focusedUnder((element) => element.widget is ForeignKeyboard);

  @override
  Widget build(BuildContext context) => child;
}

/// 焦點在這一塊裡面時，鍵盤打開後整個工作區的底（主題的掛勾 app，ui/theme_surface.dart 的 AppSurface）跟著往上移一個鍵盤
/// 高。包在會話底部的輸入區、終端與新会话頁的輸入卡外面：iPhone 主畫面 App 裡的網頁端在這幾處聚焦時，`.app`
/// 的底邊貼著鍵盤上緣（會話輸入卡、新会话頁是 iOS 把整頁捲到底，終端與輸入區的其他欄位由 viewport.ts 的 pushesFor 往上推）；
/// 其他欄位（搜尋、設定頁）不移，主題的底留在畫面底部、被鍵盤蓋住。
class KeyboardLift extends StatelessWidget {
  const KeyboardLift({super.key, required this.child});

  final Widget child;

  /// 現在的焦點在不在某個 [KeyboardLift] 裡面。
  static bool get focused => _focusedUnder((element) => element.widget is KeyboardLift);

  @override
  Widget build(BuildContext context) => child;
}

/// 現在的焦點在不在 App 自己的輸入元件上：EditableText，與自己接輸入法的終端（直接键入）、程式碼編輯器，它們的 State
/// 都是 TextInputClient，焦點掛在它們底下。「标注这个画面…」截圖前也照它確認輸入框已經失焦（ui/app_shot.dart）。
bool get appInputFocused => _focusedUnder((element) => element is StatefulElement && element.state is TextInputClient);

/// 焦點所在的元件往上找得到符合 [test] 的元件。焦點的元件剛被拿掉、還沒收掉的那一格（Focus 先把節點停在根上）往上找會
/// 觸發除錯時的斷言，當成找不到。
bool _focusedUnder(bool Function(Element element) test) {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null || !context.mounted) return false;
  var found = false;
  try {
    context.visitAncestorElements((element) {
      found = test(element);
      return !found;
    });
  } on FlutterError {
    return false;
  }
  return found;
}

class KeyboardBar extends StatefulWidget {
  const KeyboardBar({super.key, required this.child, this.enabled});

  final Widget child;

  /// 要不要這一列（測試用）；不給時照平台：iOS、Android 的原生版才有。
  final bool? enabled;

  /// 目前顯示在原生鍵盤條左側的快捷操作清單（無操作時為空，保持原樣零回歸）。
  static final ValueNotifier<List<KeyboardBarAction>> actions = ValueNotifier<List<KeyboardBarAction>>(const []);

  static final _owners = <Object, List<KeyboardBarAction>>{};

  /// 以 [owner] 註冊或更新一組左側快捷操作；最近一次啟用的擁有者優先顯示。
  static void setActions(Object owner, List<KeyboardBarAction> items) {
    if (items.isEmpty) {
      clearActions(owner);
      return;
    }
    _owners.remove(owner);
    _owners[owner] = List<KeyboardBarAction>.unmodifiable(items);
    actions.value = _owners.values.last;
  }

  /// 移除 [owner] 註冊的快捷操作，並回退至前一個仍在線的擁有者或清空。
  static void clearActions(Object owner) {
    if (_owners.remove(owner) == null) return;
    actions.value = _owners.isEmpty ? const [] : _owners.values.last;
  }

  /// 測試用：重置所有全域註冊的操作。
  @visibleForTesting
  static void resetActions() {
    _owners.clear();
    actions.value = const [];
  }

  @override
  State<KeyboardBar> createState() => _KeyboardBarState();
}

class _KeyboardBarState extends State<KeyboardBar> {
  /// 鍵盤是平台元件的（網頁框裡的輸入框）：鍵盤升起的那一刻焦點不在 App 自己的輸入元件上、或焦點移進 [ForeignKeyboard]
  /// 時算是；App 的輸入元件拿到焦點、或鍵盤收到零時清掉。點「收起键盘」之後焦點先離開輸入框、鍵盤才往下收，這段期間照舊
  /// 算 App 的：這一列跟著鍵盤收，不在焦點離開的那一格整列拿掉（見 test/keyboard_close_test.dart）。
  var _foreign = false;

  /// 上一次的鍵盤高度（看鍵盤是不是剛升起）。
  var _keyboard = 0.0;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_focusChanged);
    KeyboardBar.actions.addListener(_actionsChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    if (keyboard == 0) {
      _foreign = false;
    } else if (_keyboard == 0) {
      _foreign = ForeignKeyboard.focused || !appInputFocused;
    }
    _keyboard = keyboard;
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_focusChanged);
    KeyboardBar.actions.removeListener(_actionsChanged);
    super.dispose();
  }

  void _actionsChanged() {
    if (!mounted) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      SchedulerBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
    } else {
      setState(() {});
    }
  }

  void _focusChanged() {
    var foreign = _foreign;
    if (ForeignKeyboard.focused) {
      foreign = true;
    } else if (appInputFocused) {
      foreign = false;
    }
    if (foreign != _foreign && mounted) setState(() => _foreign = foreign);
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    final child = widget.child;
    final wanted =
        !_foreign &&
        (widget.enabled ??
            (!kIsWeb &&
                (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android)));
    final keyboard = media.viewInsets.bottom;
    // 最後一段跟著系統鍵盤收至零，不能在鍵盤消失的那一格才整列移除，否則頁面會再跳 36。
    final height = wanted ? keyboard.clamp(0.0, keyboardBarHeight).toDouble() : 0.0;
    final shown = height > 0;
    final c = TapTheme.colorsOf(context);
    final barActions = KeyboardBar.actions.value;
    final dismiss = Semantics(
      container: true,
      button: true,
      label: '收起键盘',
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
        child: SizedBox(
          width: 52,
          height: keyboardBarHeight,
          child: Center(child: TapIconView(TapIcon.check, size: 20, stroke: 2, color: c.brand)),
        ),
      ),
    );
    // 鍵盤開著沒有，底下都是同一棵樹（只換鍵盤的高），頁面的狀態不會重建。
    return Stack(
      children: [
        MediaQuery(
          data: shown ? media.copyWith(viewInsets: media.viewInsets.copyWith(bottom: keyboard + height)) : media,
          child: child,
        ),
        if (shown)
          Positioned(
            left: 0,
            right: 0,
            bottom: keyboard,
            height: height,
            // 點這一列不算點到輸入框外面（不然輸入框先失去焦點、再處理點按）。
            child: ClipRect(
              child: OverflowBox(
                alignment: Alignment.topCenter,
                minHeight: keyboardBarHeight,
                maxHeight: keyboardBarHeight,
                // 裁切整列而不壓扁圖示，附加留白與看得到的高度一致。
                child: TextFieldTapRegion(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: c.surface,
                      border: Border(top: BorderSide(color: c.border)),
                    ),
                    child: barActions.isEmpty
                        ? Align(alignment: Alignment.centerRight, child: dismiss)
                        : Row(
                            children: [
                              Expanded(
                                child: SingleChildScrollView(
                                  scrollDirection: Axis.horizontal,
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    spacing: 6,
                                    children: [for (final action in barActions) _KeyboardBarPill(action: action)],
                                  ),
                                ),
                              ),
                              Container(width: 1, height: 18, color: c.border),
                              dismiss,
                            ],
                          ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _KeyboardBarPill extends StatefulWidget {
  const _KeyboardBarPill({required this.action});

  final KeyboardBarAction action;

  @override
  State<_KeyboardBarPill> createState() => _KeyboardBarPillState();
}

class _KeyboardBarPillState extends State<_KeyboardBarPill> {
  var _down = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final action = widget.action;
    final enabled = action.enabled;
    final active = action.active;
    final hasText = action.shortLabel != null && action.shortLabel!.isNotEmpty;
    final ink = active ? c.brand : (_down ? c.fg : c.fg2);
    final bg = active ? c.brandSoft : (_down ? c.buttonHoverBg : c.muted);
    final border = active ? c.brand.withValues(alpha: 0.45) : c.border;
    return FocusTap(
      key: ValueKey('kbd-bar:${action.id}'),
      onTap: enabled ? action.onTap : null,
      radius: TapSizes.radiusSm,
      onPress: (down) => setState(() => _down = down),
      child: Semantics(
        container: true,
        button: true,
        enabled: enabled,
        selected: active ? true : null,
        label: action.label,
        excludeSemantics: true,
        onTap: enabled ? action.onTap : null,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: enabled ? (_) => setState(() => _down = true) : null,
          onTapCancel: () => setState(() => _down = false),
          onTapUp: (_) => setState(() => _down = false),
          onTap: enabled ? action.onTap : null,
          child: Opacity(
            opacity: enabled ? 1 : 0.45,
            child: Container(
              height: 28,
              padding: EdgeInsets.symmetric(horizontal: hasText ? 9 : 8),
              decoration: BoxDecoration(
                color: bg,
                border: Border.all(color: border),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4,
                children: [
                  if (action.icon != null) TapIconView(action.icon!, size: 14, color: ink),
                  if (hasText)
                    Text(
                      action.shortLabel!,
                      maxLines: 1,
                      style: TapText.sans(
                        11.6071,
                        height: 15.5,
                        weight: FontWeight.w500,
                        letterSpacing: noSpacing,
                        color: ink,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
