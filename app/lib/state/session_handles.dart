// 開著（保持掛載）的會話畫面替別處做的事（網頁端 App.tsx 的 handles 與 SessionView.tsx 的 SessionHandle）：會話欄選單的
// 「恢复」由它做，帶回這段對話最後的模型、審批模式與思考強度（在會話裡改過的，恢復後不會變回開始時的）；畫面沒開著時
// 會話欄照原本的啟動參數恢復。搜尋面板的「复制当前输出」也由正在看的那個會話畫面做（handle 的 copy）；「标注这个画面…」
// 標好的截圖與那段話放進那個會話的輸入卡（handle 的 feedback）。
// 標籤頁總覽另經由這裡讀取已載入會話的最後一輪摘要（[digests]），並與對話頁共用審批送出與防重送鎖（[approvals]、[decide]）。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../logic/approval_flow.dart' show Decision;
import '../logic/preview_feedback.dart' show ComposerFeedback;
import 'session_digest.dart' show SessionDigests;

const _approvalResolvedGrace = Duration(seconds: 5);

typedef SessionDecideHandle = Future<void> Function(
  String approvalId,
  Decision decision, {
  Map<String, Object>? answers,
  int? option,
});

/// 對話頁與標籤頁總覽共用的審批送出狀態：防止兩處重複送出同一個 `approvalId`，並在送出成功後於下次快照到達前先反映新狀態。
class ApprovalSendGate extends ChangeNotifier {
  final _inFlight = <String, String>{};
  final _resolved = <String, bool>{};
  final _timers = <String, Timer>{};

  bool isBusy(String approvalId) => _inFlight.containsKey(approvalId);
  String? busyAction(String approvalId) => _inFlight[approvalId];

  Set<String> get resolvedIds => Set<String>.unmodifiable(_resolved.keys);
  Set<String> get workingResolvedIds => {
    for (final MapEntry(:key, :value) in _resolved.entries)
      if (value) key,
  };

  bool isResolved(String approvalId) => _resolved.containsKey(approvalId);

  /// 嘗試取得送出鎖；同一筆請求正在處理或剛完成時傳回 false，阻止重複送出。
  bool tryAcquire(String approvalId, String action) {
    if (_inFlight.containsKey(approvalId) || _resolved.containsKey(approvalId)) return false;
    _inFlight[approvalId] = action;
    notifyListeners();
    return true;
  }

  /// 後端回 `approval_in_progress` 時維持鎖定最多 15 秒，避免再次點擊重送。
  void holdInProgress(String approvalId, [Duration duration = const Duration(seconds: 15)]) {
    _inFlight[approvalId] = _inFlight[approvalId] ?? 'locked';
    _timers.remove('busy:$approvalId')?.cancel();
    _timers['busy:$approvalId'] = Timer(duration, () {
      _timers.remove('busy:$approvalId');
      if (_inFlight.remove(approvalId) != null) notifyListeners();
    });
    notifyListeners();
  }

  void release(String approvalId) {
    _timers.remove('busy:$approvalId')?.cancel();
    if (_inFlight.remove(approvalId) != null) notifyListeners();
  }

  /// 送出成功後暫記已處理（[working] 為真時卡片先轉為工作中），寬限期過後交回即時快照。
  void markResolved(String approvalId, {required bool working, Duration grace = _approvalResolvedGrace}) {
    _timers.remove('busy:$approvalId')?.cancel();
    _inFlight.remove(approvalId);
    _resolved[approvalId] = working;
    _timers.remove('done:$approvalId')?.cancel();
    _timers['done:$approvalId'] = Timer(grace, () {
      _timers.remove('done:$approvalId');
      if (_resolved.remove(approvalId) != null) notifyListeners();
    });
    notifyListeners();
  }

  void reset() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _inFlight.clear();
    _resolved.clear();
    notifyListeners();
  }
}

class SessionHandles {
  SessionHandles._();

  static final _restores = <String, Future<void> Function()>{};
  static final _copies = <String, Future<void> Function()>{};
  static final _feedbacks = <String, Future<void> Function(ComposerFeedback)>{};
  static final _decides = <String, SessionDecideHandle>{};

  /// 對話頁與標籤頁總覽共用的審批防重送與完成過渡狀態。
  static final approvals = ApprovalSendGate();

  /// 會話畫面開著：登記它的恢復、複製輸出、放進輸入卡與審批送出（同一個會話後登記的算數）。
  static void register(
    String session,
    Future<void> Function() restore, {
    Future<void> Function()? copy,
    Future<void> Function(ComposerFeedback)? feedback,
    SessionDecideHandle? decide,
  }) {
    _restores[session] = restore;
    if (copy != null) _copies[session] = copy;
    if (feedback != null) _feedbacks[session] = feedback;
    if (decide != null) _decides[session] = decide;
  }

  /// 會話畫面收掉：拿掉自己登記的那一個（同一個會話已經換成別的畫面登記的不動）。摘要快取保留供未掛載標籤卡顯示。
  static void unregister(
    String session,
    Future<void> Function() restore, {
    Future<void> Function()? copy,
    Future<void> Function(ComposerFeedback)? feedback,
    SessionDecideHandle? decide,
  }) {
    if (_restores[session] == restore) _restores.remove(session);
    if (copy != null && _copies[session] == copy) _copies.remove(session);
    if (feedback != null && _feedbacks[session] == feedback) _feedbacks.remove(session);
    if (decide != null && _decides[session] == decide) _decides.remove(session);
  }

  /// 會話刪除時一併移除摘要快取。
  static void removeDigest(String session) => SessionDigests.instance.remove(session);

  /// 由開著的會話畫面恢復；沒開著時是 null（照原本的啟動參數恢復）。沒開成的原因寫在那個畫面上，這裡不丟出。
  static Future<void>? restore(String session) => _restores[session]?.call();

  /// 由開著的會話畫面把終端的輸出放進剪貼簿（網頁端 handles 的 copy；結果寫在提醒上）；沒開著時是 null。
  static Future<void>? copy(String session) => _copies[session]?.call();

  /// 標注好的回饋放進開著的會話畫面的輸入卡（網頁端 handles 的 feedback：截圖上傳、那段話接進草稿）；沒開著時是 null。
  /// 上傳失敗、會話已結束時丟出（寫在標注的畫面上）。
  static Future<void>? feedback(String session, ComposerFeedback feedback) => _feedbacks[session]?.call(feedback);

  /// 該會話目前是否保持掛載並可直接沿用對話頁的審批送出通道（含終端輸入權與終端選單驅動）。
  static bool hasDecide(String session) => _decides.containsKey(session);

  /// 由開著的會話畫面送出審批或提問答案；未掛載時傳回 null，由總覽頁走同一套 API 規則送出。
  static Future<void>? decide(
    String session,
    String approvalId,
    Decision decision, {
    Map<String, Object>? answers,
    int? option,
  }) => _decides[session]?.call(approvalId, decision, answers: answers, option: option);

  /// 測試用：清掉登記的。
  @visibleForTesting
  static void reset() {
    _restores.clear();
    _copies.clear();
    _feedbacks.clear();
    _decides.clear();
    SessionDigests.instance.clearAll();
    approvals.reset();
  }
}
