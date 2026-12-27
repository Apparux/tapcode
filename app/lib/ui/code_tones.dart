// 對話裡的代碼與命令：官方配色用淡底與細邊，跟正文是同一張紙，不放一整塊深色。主題自己寫了 --code-bg 時照主題的（它的
// --code-fg、--hl-* 是照那個底色配的）。上色只用現有的設計變數，跟步驟、批准卡裡的命令同一套（ui/shell_text.dart）。
import 'package:flutter/widgets.dart' show Color;

import '../theme/color_mix.dart' show MixSpace;
import '../theme/theme.dart';
import 'controls.dart';

/// 對話裡一塊一塊的淡底（步驟的記錄、代碼、批准卡裡的命令）：比頁面沉一點，靠細邊而不是深淺分出範圍。
/// 在 oklab 裡混：兩邊都接近灰色，照 oklch 混會經過別的色相（Claude Code 的暖灰變成淡粉紅）。
Color sunkOf(TapColors c) => mix(c.muted, 0.65, c.bg, space: MixSpace.oklab);

/// [c] 的代碼配色：還是官方的深色底時換成淡底的一組。已經放在淡底裡的（步驟展開後的命令）用 [bg] 指定底色，不然兩層同色
/// 分不出邊界。
TapColors codeTones(TapColors c, {required bool dark, Color? bg}) {
  final official = dark ? TapColors.dark : TapColors.light;
  if (c.codeBg.toARGB32() != official.codeBg.toARGB32()) return c;
  return c.copyWith(
    codeBg: bg ?? sunkOf(c),
    codeFg: c.fg2,
    codeBorder: c.border,
    hlKeyword: c.brand,
    hlString: c.success,
    hlNumber: c.fg,
    hlComment: c.mutedFg,
    hlFunction: c.fg,
    hlType: c.fg,
    hlAttr: c.fg,
    hlMeta: c.mutedFg,
    hlAdd: c.success,
    hlDel: c.destructive,
  );
}
