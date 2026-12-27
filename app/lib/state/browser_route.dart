// 網頁版的網址跟著正在看的會話（網頁端 web/src/App.tsx 的 select、leave 與 router.tsx 的 hash 路由，網址的寫法見
// logic/page_route.dart）：
// - 打開頁面時網址是 `#/s/<會話>`（點通知開了新視窗、書籤）：交給 AppLinks，工作區第一次決定打開哪個會話時照它，不先打開上次看的。
// - 換會話時改網址：電腦上使用者點選的新增一筆瀏覽紀錄（上一頁回到前一個會話），自動改選、修正網址時取代目前這筆；手機上
//   一律取代（有上一頁時 iOS 會把左緣的滑動拿去「返回」，左緣要留給會話欄）。沒有打開會話時是 `#/`。
// - 上一頁、下一頁、手動改網址：換到那個會話（經 AppLinks，找不到時提示）；回到 `#/` 時跟網頁端一樣重新挑一個會話（[onHome]）。
// 原生版沒有網址，這裡都不做事。
import 'package:flutter/foundation.dart';

import '../logic/app_link.dart';
import '../logic/page_route.dart';
import '../platform/page.dart';
import '../platform/platform.dart' show isWebApp;
import 'app_links.dart';

class BrowserRoute {
  BrowserRoute._();

  static final instance = BrowserRoute._();

  var _started = false;

  /// 網址上現在寫的會話（null 是 `#/`）；還沒寫過、不是會話的網址（`#/pair/…`）時是 [_unset]。
  Object? _shown = _unset;
  static const _unset = Object();

  /// 網址回到 `#/`（上一頁、手動改網址）：工作區重新挑一個會話。
  VoidCallback? onHome;

  /// 打開頁面時讀一次網址，之後聽上一頁、下一頁。
  void start() {
    if (!isWebApp || _started) return;
    _started = true;
    _take(currentFragment, initial: true);
    watchFragment(_take);
  }

  void _take(String fragment, {bool initial = false}) {
    final route = parseSessionRoute(fragment);
    if (route != null) {
      // 通知開的新視窗帶著 `?result`：記下要打開交付卡，網址改回會話本身。
      if (route.result) {
        writeFragment(sessionFragment(route.session), replace: true);
      } else if (_shown == route.session) {
        return;
      }
      _shown = route.session;
      AppLinks.instance.openSession(route.session, result: route.result);
      return;
    }
    if (parsePoolRoute(fragment) case final pool?) {
      // 共享資料夾的通知：打開它的詳情，網址改回正在看的會話（打開頁面時還沒有，決定了才寫）。
      if (!identical(_shown, _unset)) writeFragment(sessionFragment(_shown as String?), replace: true);
      AppLinks.instance.open(AppLink.pool(pool));
      return;
    }
    if (!isHomeFragment(fragment) || initial) return;
    if (_shown == null) return;
    _shown = null;
    onHome?.call();
  }

  /// 正在看 [session]（null 是沒有打開會話）：照它改網址；[push] 時新增一筆瀏覽紀錄（電腦上使用者點選的）。網址已經是它就不動。
  void show(String? session, {bool push = false}) {
    if (!isWebApp || _shown == session) return;
    // 第一次寫（網址還是打開頁面時的樣子）一律取代：上一頁不回到沒有會話的那一筆。
    final first = identical(_shown, _unset);
    _shown = session;
    writeFragment(sessionFragment(session), replace: first || !push);
  }

  @visibleForTesting
  void reset() {
    _shown = _unset;
    onHome = null;
  }
}
