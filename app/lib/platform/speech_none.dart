// 原生版經平台通道念（見 speech.dart）；網頁版在 speech_web.dart。
Future<bool> speak(String text, void Function() done) async => false;

Future<void> stop() async {}
