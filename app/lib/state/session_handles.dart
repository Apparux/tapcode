// 開著（保持掛載）的會話畫面替別處做的事（網頁端 App.tsx 的 handles 與 SessionView.tsx 的 SessionHandle）：會話欄選單的
// 「恢复」由它做，帶回這段對話最後的模型、審批模式與思考強度（在會話裡改過的，恢復後不會變回開始時的）；畫面沒開著時
// 會話欄照原本的啟動參數恢復。搜尋面板的「复制当前输出」也由正在看的那個會話畫面做（handle 的 copy）；「标注这个画面…」
// 標好的截圖與那段話放進那個會話的輸入卡（handle 的 feedback）。
import 'package:flutter/foundation.dart';

import '../logic/preview_feedback.dart' show ComposerFeedback;

class SessionHandles {
  SessionHandles._();

  static final _restores = <String, Future<void> Function()>{};
  static final _copies = <String, Future<void> Function()>{};
  static final _feedbacks = <String, Future<void> Function(ComposerFeedback)>{};

  /// 會話畫面開著：登記它的恢復、複製輸出與放進輸入卡（同一個會話後登記的算數）。
  static void register(
    String session,
    Future<void> Function() restore, {
    Future<void> Function()? copy,
    Future<void> Function(ComposerFeedback)? feedback,
  }) {
    _restores[session] = restore;
    if (copy != null) _copies[session] = copy;
    if (feedback != null) _feedbacks[session] = feedback;
  }

  /// 會話畫面收掉：拿掉自己登記的那一個（同一個會話已經換成別的畫面登記的不動）。
  static void unregister(
    String session,
    Future<void> Function() restore, {
    Future<void> Function()? copy,
    Future<void> Function(ComposerFeedback)? feedback,
  }) {
    if (_restores[session] == restore) _restores.remove(session);
    if (copy != null && _copies[session] == copy) _copies.remove(session);
    if (feedback != null && _feedbacks[session] == feedback) _feedbacks.remove(session);
  }

  /// 由開著的會話畫面恢復；沒開著時是 null（照原本的啟動參數恢復）。沒開成的原因寫在那個畫面上，這裡不丟出。
  static Future<void>? restore(String session) => _restores[session]?.call();

  /// 由開著的會話畫面把終端的輸出放進剪貼簿（網頁端 handles 的 copy；結果寫在提醒上）；沒開著時是 null。
  static Future<void>? copy(String session) => _copies[session]?.call();

  /// 標注好的回饋放進開著的會話畫面的輸入卡（網頁端 handles 的 feedback：截圖上傳、那段話接進草稿）；沒開著時是 null。
  /// 上傳失敗、會話已結束時丟出（寫在標注的畫面上）。
  static Future<void>? feedback(String session, ComposerFeedback feedback) => _feedbacks[session]?.call(feedback);

  /// 測試用：清掉登記的。
  @visibleForTesting
  static void reset() {
    _restores.clear();
    _copies.clear();
    _feedbacks.clear();
  }
}
