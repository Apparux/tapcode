// 點通知打開的 App 網址：`tapcode://session/<會話>?server=<backendId>[&origin=<backendId>]`，由後端
// server/src/push.rs 的 Message::app_link 產生，放在 Bark 的 url、通用 Webhook 的 appUrl，供點擊通知直接開啟對應會話
// （網頁端不能登記自訂協定，只有原生 App 有）。`server` 是發出通知的那台（設通知渠道的那台），`origin` 是會話所在的那台（從
// 連上的其他伺服器轉來的才有）。伺服器照 backendId 認（記住的伺服器的 Server.id 就是它）。收到之後怎麼找、要不要切換見
// [nextLinkStep]，畫面那一邊在 pages/workspace.dart 的 _followLink。共享資料夾的通知是
// `tapcode://pool/<share|replica>/<ID>?server=…[&origin=…]`，打開設定裡它的詳情。
import 'package:flutter/foundation.dart';

import 'page_route.dart';

/// 網址說的那個會話（或共享資料夾），與照順序去找的伺服器（backendId）。
@immutable
class AppLink {
  const AppLink({required String this.session, required this.servers, this.result = false}) : pool = null;

  /// 共享資料夾：[servers] 裡沒有它所在的那台時補在最後。
  AppLink.pool(PoolRoute this.pool, {List<String> servers = const []})
    : session = null,
      servers = [...servers, if (!servers.contains(pool.server)) pool.server],
      result = false;

  /// 會話；共享資料夾的是 null。
  final String? session;

  /// 共享資料夾；會話的是 null。
  final PoolRoute? pool;

  /// 照順序找：發出通知的那台，再來是會話所在的那台（轉來的才有）。網頁版的網址（`#/s/<會話>`，見 logic/page_route.dart）不帶
  /// 伺服器，是空的：只在目前的工作區（給這個頁面的那台與它的中轉）裡找。
  final List<String> servers;

  /// 打開後直接看最後一輪的交付卡（網頁版推送「这一轮完成了」的 `?result`）。
  final bool result;

  @override
  bool operator ==(Object other) =>
      other is AppLink &&
      other.session == session &&
      other.pool == pool &&
      listEquals(other.servers, servers) &&
      other.result == result;

  @override
  int get hashCode => Object.hash(session, pool, Object.hashAll(servers), result);

  @override
  String toString() => 'AppLink(${session ?? pool}, $servers${result ? ', result' : ''})';
}

/// 解析網址；不是這種網址（不是 tapcode://session/、tapcode://pool/，少了會話、共享或伺服器）時是 null。
AppLink? parseAppLink(String text) {
  final uri = Uri.tryParse(text.trim());
  if (uri == null || uri.scheme.toLowerCase() != 'tapcode') return null;
  final segments = [
    for (final segment in uri.pathSegments)
      if (segment.isNotEmpty) segment,
  ];
  final server = uri.queryParameters['server'] ?? '';
  if (server.isEmpty) return null;
  final origin = uri.queryParameters['origin'] ?? '';
  final servers = [server, if (origin.isNotEmpty && origin != server) origin];
  return switch ((uri.host.toLowerCase(), segments)) {
    ('session', [final session]) => AppLink(session: session, servers: servers),
    // 共享只在它所在的那台：轉來的是 origin，否則就是發出通知的那台。
    ('pool', [final kind && ('share' || 'replica'), final id]) => AppLink.pool(
      PoolRoute(id, server: servers.last, replica: kind == 'replica'),
      servers: servers,
    ),
    _ => null,
  };
}

/// 收到網址之後這一刻要做的事（見 [nextLinkStep]）。
sealed class LinkStep {
  const LinkStep();
}

/// 目前的工作區（根伺服器與它的中轉）裡有那個會話：打開它。
class LinkOpen extends LinkStep {
  const LinkOpen();
}

/// 等目前這台的清單（含中轉）讀到，或還在切換。
class LinkWait extends LinkStep {
  const LinkWait();
}

/// 換到網址寫的那台再找（跟「切换服务器」同一套：先卸載會話、關掉連線，再連新的那台）。
class LinkSwitch extends LinkStep {
  const LinkSwitch(this.server);
  final String server;

  @override
  bool operator ==(Object other) => other is LinkSwitch && other.server == server;

  @override
  int get hashCode => server.hashCode;

  @override
  String toString() => 'LinkSwitch($server)';
}

/// 網址寫的伺服器都讀到了清單，沒有這個會話（已刪除）。
class LinkMissingSession extends LinkStep {
  const LinkMissingSession();
}

/// 這台裝置沒有記住網址寫的伺服器，目前的工作區裡也沒有這個會話。
class LinkMissingServer extends LinkStep {
  const LinkMissingServer();
}

/// 換過去了卻不在那一台（切換失敗，已經提示過）：不再處理。
class LinkDrop extends LinkStep {
  const LinkDrop();
}

/// 照目前的狀況決定下一步。[saved] 是這台裝置記住的伺服器（backendId），[active] 是目前的根伺服器，[found] 是目前的工作區
/// （根與中轉）裡有沒有這個會話，[settled] 是各台都讀到了清單（或確定連不上），[tried] 是為了這個網址已經換過去、找過的那幾台
/// （換過去時記下目標與原本的那一台，免得兩台之間換來換去）。
LinkStep nextLinkStep(
  AppLink link, {
  required Iterable<String> saved,
  required String? active,
  required bool found,
  required bool settled,
  Set<String> tried = const {},
}) {
  if (found) return const LinkOpen();
  // 目前這台就是網址寫的其中一台（網頁版的網址沒寫伺服器：就是目前這台）。
  final here = active != null && (link.servers.isEmpty || link.servers.contains(active)) ? active : null;
  if (here != null && !settled) return const LinkWait();
  // 找過的：換過去的那幾台，加上目前這一台（已讀到清單，沒有這個會話）。
  final searched = {...tried, ?here};
  final savedIds = saved.toSet();
  for (final server in link.servers) {
    if (!searched.contains(server) && savedIds.contains(server)) return LinkSwitch(server);
  }
  if (here != null) return const LinkMissingSession();
  if (tried.isNotEmpty) return const LinkDrop();
  // 這台裝置沒有記住那幾台：會話也可能在目前這台的中轉裡，等清單都讀到再下結論。
  return settled ? const LinkMissingServer() : const LinkWait();
}
