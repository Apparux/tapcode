// 從別處要某個會話的畫面做一件事（網頁端 web/src/resultLink.ts 的 requestPanel、takePanel 與 App.tsx 的 jump）：
// - 打開右側欄的某個分頁：「派出去的任务」「比较方案」的「看改动」、審查那一列的「看意见」直接看那個會話的「改动」。
// - 跳到對話裡的某一處：「搜索所有对话」點了某一處，打開對話後往前讀到那裡、捲過去並閃一下。
// 那個會話已經在眼前就馬上做（會話畫面聽著），否則等它在眼前時做（取了就清掉）。
import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';

import '../logic/jump.dart';

/// 打開會話時直接打開的右側欄分頁或對話框：
/// - `changes`：看那個方案、任務的改動（對比分支，還沒提交時是未提交的改动）；
/// - `result`：交付卡（網頁版點推送「这一轮完成了」打開的，看最後一輪）；
/// - `terminal`：直接看終端畫面（團隊頁的審批卡按「在终端里选」時進入成員的會話）；
/// - `teamLeaderLeave`／`teamLeaderReturn`：在統籌會話頁打開右側欄團隊分頁並開啟統籌休假／銷假對話框，沿用統籌頁的輸入權憑證；
/// - `teamDashboard`：在統籌會話頁切換至「面板」分頁並顯示概覽。
enum PanelRequest { changes, result, terminal, teamLeaderLeave, teamLeaderReturn, teamDashboard }

class SessionRequests extends ChangeNotifier {
  SessionRequests._();

  static final instance = SessionRequests._();

  /// 統籌休假／銷假表單待辦請求的有效期限：超過此時間仍未被取走即視為切換未完成而丟棄，避免日後開啟該會話時突然彈出。
  static Duration leaderSheetRequestTtl = const Duration(seconds: 5);

  final _panels = <String, ({PanelRequest panel, DateTime at})>{};

  /// 一次只跳一處（網頁端 App 的 jump 只有一個）。
  ({String session, Jump jump})? _jump;

  /// 記憶體保護頁內提示點選後，要求目標會話捲動至指定事故卡片。
  ({String session, String incidentId})? _memoryGuard;

  /// 要某個會話打開某個分頁。
  void requestPanel(String session, PanelRequest panel) {
    _panels[session] = (panel: panel, at: clock.now());
    notifyListeners();
  }

  /// 清除指定會話的待辦分頁請求（切換失敗時避免殘留至下次打開該會話）。
  void clearPanel(String session, {PanelRequest? only}) {
    final existing = _panels[session];
    if (existing == null) return;
    if (only != null && existing.panel != only) return;
    _panels.remove(session);
  }

  /// 這個會話等著打開哪個分頁（取了就清掉；過期的統籌休假／銷假請求自動丟棄）。
  PanelRequest? takePanel(String session) {
    final entry = _panels.remove(session);
    if (entry == null) return null;
    if (entry.panel == PanelRequest.teamLeaderLeave ||
        entry.panel == PanelRequest.teamLeaderReturn ||
        entry.panel == PanelRequest.teamDashboard) {
      if (clock.now().difference(entry.at) > leaderSheetRequestTtl) return null;
    }
    return entry.panel;
  }

  /// 要某個會話跳到對話裡的某一處（換掉之前還沒跳的）。
  void requestJump(String session, Jump jump) {
    _jump = (session: session, jump: jump);
    notifyListeners();
  }

  /// 這個會話等著跳到哪裡（跳過了或放棄了用 [clearJump] 清掉）。
  Jump? jumpOf(String session) => _jump?.session == session ? _jump!.jump : null;

  void clearJump(String session) {
    if (_jump?.session == session) _jump = null;
  }

  /// 要某個會話打開對話並捲動至指定的記憶體保護事故卡片。
  void requestMemoryGuard(String session, String incidentId) {
    _memoryGuard = (session: session, incidentId: incidentId);
    notifyListeners();
  }

  /// 這個會話等待捲動定位的記憶體保護事故 ID。
  String? memoryGuardOf(String session) => _memoryGuard?.session == session ? _memoryGuard!.incidentId : null;

  void clearMemoryGuard(String session) {
    if (_memoryGuard?.session == session) _memoryGuard = null;
  }

  /// 測試用：清掉等著的請求。
  @visibleForTesting
  void reset() {
    _panels.clear();
    _jump = null;
    _memoryGuard = null;
  }
}
