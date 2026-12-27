// 寫了自己 harness 的那一塊（網頁端在元素上寫 data-harness：會話欄的每一列、分頁、電腦上收起的那一排的會話鈕）：主題包為
// 那個 CLI 寫了一組顏色時（theme.json 的 `variants.*.harness`），這一塊照它換色——只換那一組寫的變數，--primary 這類在根元素
// 推出來的照根元素的（CSS 的自訂屬性在宣告它的元素上代換，見 lib/theme/theme_look.dart）。終端與加進來的 CLI 沒有 harness，
// 照外面的。一律包一層（顏色沒變時是同一份，不通知底下重畫），樹的形狀不跟著主題變。
import 'package:flutter/widgets.dart';

import '../cli/index.dart' show cliOf;
import '../theme/theme.dart';
import 'notch_frame.dart' show NotchScope, notchColors;

class HarnessTheme extends StatelessWidget {
  const HarnessTheme({super.key, required this.agent, required this.child});

  /// 這一塊的會話用的 CLI（`Session.agent`）。
  final String? agent;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final look = theme.look;
    if (look == null) return theme.copyWith(child: child);
    final own = look.harnessed(cliOf(agent)?.id);
    // 會話欄的底由外框畫時，照它畫的狀態點外圈跟著換（notch_frame.dart）。
    return theme.copyWith(colors: notchColors(own.colors, NotchScope.of(context)), shadows: own.shadows, child: child);
  }
}
