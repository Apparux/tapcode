// 原生版不聽頁面的拖放事件（系統的拖放經平台通道交過來，見 drop_files.dart）；網頁版在 drop_files_web.dart。
import 'dart:ui' show Offset, VoidCallback;

import '../logic/drop_zone.dart' show DropPhase;
import 'paste_files.dart' show PastedFile;

void listenDrops({
  required DropPhase? Function(Offset point) over,
  required VoidCallback leave,
  required void Function(Offset point, List<PastedFile> files) drop,
}) {}
