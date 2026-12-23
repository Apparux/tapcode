// 原生版不聽頁面的 paste 事件（系統的「粘贴」經平台通道交過來，見 paste_files.dart）；網頁版在 paste_files_web.dart。
import 'package:flutter/foundation.dart' show ValueChanged;

import 'paste_files.dart' show PastedFile;

void listenPaste(ValueChanged<List<PastedFile>>? Function() target) {}
