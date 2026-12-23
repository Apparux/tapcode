// 網頁版不提供 App 內掃碼（手機直接使用系統相機掃二維碼開網址），以空白實作隔離 mobile_scanner，縮減網頁主包體積。
import 'package:flutter/widgets.dart';

import '../ui/dark_screen.dart';

Widget buildPlatformCamera(BuildContext context, ValueChanged<String> onCode, ValueChanged<String> onProblem) {
  onProblem('此设备没有可用的相机。');
  return const ColoredBox(color: darkBackdrop);
}
