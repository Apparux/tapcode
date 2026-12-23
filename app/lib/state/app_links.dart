// 系統交來、還沒打開的 App 網址（點 Bark 通知、通用 Webhook 的 appUrl：tapcode://session/<會話>?server=<backendId>，見
// logic/app_link.dart）。平台通道收到就記在這裡（platform/app_link_channel.dart，main.dart 接上），工作區頁照它找出記住的那台
// 伺服器、必要時切換過去，再打開那個會話（pages/workspace.dart 的 _followLink）。切換會重建工作區頁，所以記在頁面外面；一次只記
// 一個（新的換掉還沒打開的）。還沒登入時留著，登入之後接著打開。對應網頁端點推送通知打開會話（web/public/sw.js 的
// notificationclick、resultLink.ts）；macOS 版點系統通知也經這裡（[open]，見 state/desktop_notices.dart）。
import 'package:flutter/foundation.dart';

import '../logic/app_link.dart';

class AppLinks extends ChangeNotifier {
  AppLinks._();

  static final instance = AppLinks._();

  AppLink? _pending;
  final _tried = <String>{};
  var _invalid = false;

  /// 等著打開的那一個。
  AppLink? get pending => _pending;

  /// 網頁版的網址（`#/s/<會話>`：打開頁面時的網址、上一頁與下一頁、點推送通知，見 state/browser_route.dart）：只在目前的工作區
  /// 裡找，[result] 時打開後直接看交付卡。換掉還沒打開的那一個。
  void openSession(String session, {bool result = false}) {
    _pending = AppLink(session: session, servers: const [], result: result);
    _tried.clear();
    notifyListeners();
  }

  /// 點擊 macOS 的系統通知（state/desktop_notices.dart）：發出通知的那台伺服器的那個會話，必要時先換到那台；[AppLink.result] 時
  /// 打開後直接看交付卡。換掉還沒打開的那一個。
  void open(AppLink link) {
    _pending = link;
    _tried.clear();
    notifyListeners();
  }

  /// 為了 [pending] 已經換過去、找過的伺服器（見 logic/app_link.dart 的 nextLinkStep）。
  Set<String> get tried => Set.unmodifiable(_tried);

  /// 收到了格式有誤的 tapcode:// 網址，還沒提示。
  bool get invalid => _invalid;

  /// 收到一個網址：換掉還沒打開的那一個；格式有誤的記下來提示一次。
  void receive(String url) {
    final link = parseAppLink(url);
    if (link == null) {
      _invalid = true;
    } else {
      _pending = link;
      _tried.clear();
    }
    notifyListeners();
  }

  /// 為了這個網址換到 [server]（原本是 [from]）。
  void switched(String server, String? from) {
    _tried.add(server);
    if (from != null) _tried.add(from);
  }

  /// 打開了、找不到或放棄：不再處理。
  void done() {
    _pending = null;
    _tried.clear();
  }

  /// 提示過格式有誤了。
  void shownInvalid() => _invalid = false;

  /// 測試的 setUp 清掉（全域的狀態）。
  @visibleForTesting
  void reset() {
    done();
    _invalid = false;
  }
}
