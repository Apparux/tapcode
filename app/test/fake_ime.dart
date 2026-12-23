// 照 iOS 引擎（engine/src/flutter/shell/platform/darwin/ios/framework/Source/FlutterTextInputPlugin.mm）寫的假輸入法：
// 自己接輸入法的元件（終端的直接鍵入、程式碼編輯器）共用此假輸入法來測試快速打字。
// - 框架以 TextInput.setEditingState 送來的值要等 [receive]、[receiveNext] 才套用，套用之後不通知框架
//   （setTextInputState 不回報）：模擬框架送出的值尚未到達平台時，輸入法接著在舊的字上打。
// - 元件開啟 delta（TextInput.setClient 的 enableDeltaModel）時，改動先排著，[flush] 時一次送一批
//   （TextInputClient.updateEditingStateWithDeltas；iOS 把主執行緒同一輪的改動合成一批），每一筆帶著改之前的字與改動當下
//   的選取、組字範圍；沒開時每次改動送整個值（TextInputClient.updateEditingState）。
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// 假的 iOS 輸入法：自己記著輸入框的字、選取與組字範圍。
class FakeIme {
  FakeIme(this.tester);

  final WidgetTester tester;
  var text = '';
  var selection = const TextSelection.collapsed(offset: 0);
  var marked = TextRange.empty;

  /// 已套用框架送來的第幾個值（照 testTextInput.log 裡 TextInput.setEditingState 的順序）。
  var _received = 0;
  final _pending = <MethodCall>[];
  final _deltas = <Map<String, Object>>[];

  int get caret => selection.extentOffset;

  int get _client =>
      (tester.testTextInput.log.lastWhere((call) => call.method == 'TextInput.setClient').arguments as List)[0] as int;

  bool get _deltaModel => tester.testTextInput.setClientArgs?['enableDeltaModel'] == true;

  List<Map<String, dynamic>> get _states => [
    for (final call in tester.testTextInput.log)
      if (call.method == 'TextInput.setEditingState') call.arguments as Map<String, dynamic>,
  ];

  /// 框架到目前為止送來幾個值。
  int get sent => _states.length;

  /// 框架送來、平台尚未套用的值有幾個。
  int get unreceived {
    final count = _states.length;
    if (_received > count) _received = 0;
    return count - _received;
  }

  /// 平台收到框架送來的所有值（照順序套用，最後一個生效）。
  void receive() {
    while (receiveNext()) {}
  }

  /// 平台收到框架送來的前 [count] 個值（[sent] 記下的數目）。
  void receiveUpTo(int count) {
    while (_received < count && receiveNext()) {}
  }

  /// 平台收到框架送來、尚未套用的值裡最早的一個；沒有時傳回 false。
  bool receiveNext() {
    if (unreceived == 0) return false;
    final state = _states[_received++];
    text = state['text'] as String;
    final base = state['selectionBase'] as int;
    final extent = state['selectionExtent'] as int;
    selection = TextSelection(baseOffset: base.clamp(0, text.length), extentOffset: extent.clamp(0, text.length));
    final start = state['composingBase'] as int;
    final end = state['composingExtent'] as int;
    marked = start >= 0 && end > start ? TextRange(start: start, end: end) : TextRange.empty;
    return true;
  }

  /// insertText:（打字、選字、預測列插入一個詞、貼上）：換掉組字範圍，沒有組字時換掉選取。
  void insertText(String value) => replace(_target, value);

  /// replaceRange:withText:（預測列、自動修正換掉前一個詞）：游標放在換上的字後面，組字結束。
  void replace(TextRange range, String value) {
    final old = text;
    text = range.textBefore(text) + value + range.textAfter(text);
    selection = TextSelection.collapsed(offset: range.start + value.length);
    marked = TextRange.empty;
    _emit(old, range, value);
  }

  /// 換掉游標前面 [length] 個字（預測列、自動修正換掉剛打的詞）。
  void replaceBefore(int length, String value) => replace(TextRange(start: caret - length, end: caret), value);

  /// setMarkedText:selectedRange:（拼音組字）：換掉組字範圍（沒有組字時換掉選取），新的字成為組字範圍，游標在它後面。
  void setMarkedText(String value) {
    final range = _target;
    final old = text;
    text = range.textBefore(text) + value + range.textAfter(text);
    selection = TextSelection.collapsed(offset: range.start + value.length);
    marked = value.isEmpty ? TextRange.empty : TextRange(start: range.start, end: range.start + value.length);
    _emit(old, range, value);
  }

  /// unmarkText（組字照原樣確定）：字不變，組字結束。
  void unmarkText() {
    if (!marked.isValid || marked.isCollapsed) return;
    marked = TextRange.empty;
    _emit(text, null, '');
  }

  /// deleteBackward：有選取時刪掉選取；沒有時刪掉游標前面一個字（表情整個刪）。游標在最前面時什麼都不做（不通知 App）。
  void deleteBackward() {
    if (!selection.isCollapsed) {
      replace(TextRange(start: selection.start, end: selection.end), '');
      return;
    }
    if (caret == 0) return;
    var start = caret - 1;
    final unit = text.codeUnitAt(start);
    if (start > 0 && unit >= 0xDC00 && unit <= 0xDFFF) start--;
    replace(TextRange(start: start, end: caret), '');
  }

  TextRange get _target =>
      marked.isValid && !marked.isCollapsed ? marked : TextRange(start: selection.start, end: selection.end);

  /// 一次改動通知框架。[range] 是 null 時是只改了選取或組字（iOS 的 TextEditingDelta 只帶字時 deltaStart、deltaEnd 是 -1）。
  void _emit(String old, TextRange? range, String value) {
    final state = {
      'selectionBase': selection.baseOffset,
      'selectionExtent': selection.extentOffset,
      'selectionAffinity': 'TextAffinity.downstream',
      'selectionIsDirectional': false,
      'composingBase': marked.isValid ? marked.start : -1,
      'composingExtent': marked.isValid ? marked.end : -1,
    };
    if (_deltaModel) {
      _deltas.add({
        'oldText': old,
        'deltaText': value,
        'deltaStart': range?.start ?? -1,
        'deltaEnd': range?.end ?? -1,
        ...state,
      });
    } else {
      _flushDeltas();
      _pending.add(
        MethodCall('TextInputClient.updateEditingState', [
          _client,
          {'text': text, ...state},
        ]),
      );
    }
  }

  void _flushDeltas() {
    if (_deltas.isEmpty) return;
    _pending.add(
      MethodCall('TextInputClient.updateEditingStateWithDeltas', [
        _client,
        {'deltas': List.of(_deltas)},
      ]),
    );
    _deltas.clear();
  }

  /// 平台把排著的改動送給框架。
  Future<void> flush() async {
    _flushDeltas();
    final calls = List.of(_pending);
    _pending.clear();
    for (final call in calls) {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        SystemChannels.textInput.name,
        SystemChannels.textInput.codec.encodeMethodCall(call),
        (_) {},
      );
    }
    await tester.pump();
  }
}
