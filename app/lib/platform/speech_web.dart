// 網頁版的朗讀：瀏覽器的 speechSynthesis（見 speech.dart）。沒有時（舊瀏覽器、被停用）傳回 false。念完、被停下或出錯時呼叫
// [done]（speech.dart 照編號判斷是不是正在念的那一段）。
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

bool get _available => globalContext.has('speechSynthesis');

Future<bool> speak(String text, void Function() done) async {
  if (!_available) return false;
  final synth = web.window.speechSynthesis;
  synth.cancel();
  void finish(web.Event _) => done();
  final utterance = web.SpeechSynthesisUtterance(text)
    ..lang = 'zh-CN'
    // 慢一點：逐字核對時跟得上。
    ..rate = 0.8
    ..onend = finish.toJS
    ..onerror = finish.toJS;
  synth.speak(utterance);
  return true;
}

Future<void> stop() async {
  if (_available) web.window.speechSynthesis.cancel();
}
