// 網頁版的網址（網頁端 web/src/router.tsx、resultLink.ts）：`#/s/<會話>` 是正在看的會話，`#/` 是沒有打開會話。通知、書籤、瀏覽器的
// 上一頁與下一頁都靠它。推送「这一轮完成了」的網址另帶 `?result`（`#/s/<會話>?result`，見 server/src/push.rs），打開後直接看那一輪
// 的交付卡；以前整頁切換伺服器時的網址前面多一段 `@<伺服器>/`（`#/@<伺服器>/s/<會話>`），照樣認得，只取會話（會話 ID 各台不會撞）。
import 'package:flutter/foundation.dart';

/// 網址說的會話，與要不要打開交付卡。
@immutable
class SessionRoute {
  const SessionRoute(this.session, {this.result = false});

  final String session;
  final bool result;

  @override
  bool operator ==(Object other) => other is SessionRoute && other.session == session && other.result == result;

  @override
  int get hashCode => Object.hash(session, result);

  @override
  String toString() => 'SessionRoute($session${result ? ', result' : ''})';
}

final _link = RegExp(r'^/(?:@[0-9A-Za-z-]+/)?s/([\w-]+)(\?result)?$');

/// 網址 # 後面那一段（不含 #）裡的會話；不是會話的網址（`/`、`/pair/<配對碼>`）時是 null。
SessionRoute? parseSessionRoute(String fragment) {
  final match = _link.firstMatch(fragment);
  return match == null ? null : SessionRoute(match.group(1)!, result: match.group(2) != null);
}

/// 通知說的共享資料夾：[server]（backendId）那台的共享，或它取得的副本（[replica]）。
@immutable
class PoolRoute {
  const PoolRoute(this.id, {required this.server, this.replica = false});

  final String id;
  final String server;
  final bool replica;

  @override
  bool operator ==(Object other) =>
      other is PoolRoute && other.id == id && other.server == server && other.replica == replica;

  @override
  int get hashCode => Object.hash(id, server, replica);

  @override
  String toString() => 'PoolRoute(${replica ? 'replica' : 'share'} $id @ $server)';
}

final _pool = RegExp(r'^/pool/(share|replica)/([\w-]+)\?server=([\w-]+)$');

/// 網址 # 後面那一段（不含 #）裡的共享資料夾（`/pool/<share|replica>/<ID>?server=<backendId>`，見 server/src/push.rs 的
/// FolderRef）；不是時是 null。
PoolRoute? parsePoolRoute(String fragment) {
  final match = _pool.firstMatch(fragment);
  return match == null
      ? null
      : PoolRoute(match.group(2)!, server: match.group(3)!, replica: match.group(1) == 'replica');
}

/// 沒有打開會話的網址（`#/`，或根本沒有 #）。
bool isHomeFragment(String fragment) => fragment.isEmpty || fragment == '/';

/// 通知帶的網址（`/#/s/<會話>`，可能帶 `?result`）裡的會話。
SessionRoute? notificationRoute(String url) {
  final at = url.indexOf('#');
  return at < 0 ? null : parseSessionRoute(url.substring(at + 1));
}

/// 通知帶的網址裡的共享資料夾。
PoolRoute? notificationPool(String url) {
  final at = url.indexOf('#');
  return at < 0 ? null : parsePoolRoute(url.substring(at + 1));
}

/// 正在看 [session] 時網址 # 後面那一段（沒有打開會話時是 `/`）。
String sessionFragment(String? session) => session == null ? '/' : '/s/$session';
