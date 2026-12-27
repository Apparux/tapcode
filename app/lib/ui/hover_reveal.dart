// 平常收著、滑過才出現的按鈕（輪末的複製與更多、代碼區塊的複製）：位置一直留著，出現時旁邊的字不會挪動。鍵盤停在裡面時也
// 要看得到，所以焦點進來就顯示；讀屏不管看不看得到都讀得到。
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';

class HoverReveal extends StatefulWidget {
  const HoverReveal({super.key, required this.shown, required this.child});

  /// 滑鼠停在這一塊上（由外層判斷）、或裡面有小框開著；觸控的畫面一直給 true。
  final bool shown;
  final Widget child;

  @override
  State<HoverReveal> createState() => _HoverRevealState();
}

class _HoverRevealState extends State<HoverReveal> {
  var _focused = false;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    includeSemantics: false,
    onFocusChange: (focused) => setState(() => _focused = focused),
    child: AnimatedOpacity(
      opacity: widget.shown || _focused ? 1 : 0,
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : TapMotion.fast,
      alwaysIncludeSemantics: true,
      child: widget.child,
    ),
  );
}
