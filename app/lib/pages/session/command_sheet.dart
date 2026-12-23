// 斜杠命令面板（web/src/CommandSheet.tsx）：手機從鍵帽的「/」打開，不必切到符號鍵盤。搜尋與分組的清單跟「+」選單裡的
// 「斜杠命令」那一層是同一份（add_menu.dart 的 CommandList）；點選照會話畫面的 pickCommand：CLI 的選擇選單從膠囊彈出、
// 會打開 CLI 畫面的直接送出並切到終端，其餘放進輸入卡補參數。手機上是從右推入的一頁，電腦上是置中的對話框。
import 'package:flutter/widgets.dart';

import '../../logic/composer.dart' show SlashCommand;
import '../../ui/sheet.dart';
import '../../ui/ui_scale.dart';
import 'add_menu.dart' show CommandList;

Future<void> showCommandSheet(
  BuildContext context, {
  required List<SlashCommand> commands,
  required ValueChanged<SlashCommand> onPick,
}) => showSheet<void>(
  context,
  title: '斜杠命令',
  builder: (context) {
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    // `.sheet-body`：左右 20、底下 20，上面不留（搜尋框貼著標題列）；清單在這一頁裡捲。網頁端是整頁一起捲，搜尋框沒有
    // flex-shrink: 0，在手機上被擠成 21.5 高（網頁端的錯）：這裡照設計的 38 高。
    return Padding(
      padding: EdgeInsets.fromLTRB(20 * px, 0, 20 * px, 20 * px),
      child: CommandList(
        sheet: true,
        commands: commands,
        onPick: (item) {
          Navigator.of(context).pop();
          onPick(item);
        },
      ),
    );
  },
);
