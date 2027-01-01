// macOS 客户端的系統通知：後端的通知串流 `/api/v1/push/stream`（server/src/push.rs 的
// stream：Server-Sent Events，一則一個 JSON，跟推送的內容同一份，每 20 秒一行註解，後端關閉時結束）。這裡是純邏輯：串流的解析、
// 一則通知的內容、通知上能不能直接「允许」「拒绝」，以及點擊之後打開哪裡，照舊的托管 App（macos/Sources/TapCode/Notifier.swift、
// Backend.swift 的 Waiting）。連線與顯示在 state/desktop_notices.dart，原生那一層在 macos/Runner/AppDelegate.swift 的 SystemNotices。
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../api/models.dart' show Approval;
import 'app_link.dart';
import 'page_route.dart';

/// Server-Sent Events 的一則一則（每一行進來，一則的 data 出去）：`data:` 的那幾行接起來，空行結束一則；冒號開頭的是註解（後端每
/// 20 秒一行，保持連線）；其他欄位（event、id、retry）用不到。後端一則只寫一行 data（JSON 裡沒有換行）。
class SseDecoder extends StreamTransformerBase<String, String> {
  const SseDecoder();

  /// 不用 async*：它停在 await for 等下一行時收不掉，連線收掉時要一路取消到底下的連線。串流在一則的中途結束（後端關閉）時，
  /// 不完整的那一則不算。
  @override
  Stream<String> bind(Stream<String> lines) {
    final data = <String>[];
    return lines.transform(
      StreamTransformer<String, String>.fromHandlers(
        handleData: (line, sink) {
          if (line.isEmpty) {
            if (data.isNotEmpty) sink.add(data.join('\n'));
            data.clear();
            return;
          }
          if (line.startsWith(':')) return;
          final colon = line.indexOf(':');
          final field = colon < 0 ? line : line.substring(0, colon);
          if (field != 'data') return;
          final value = colon < 0 ? '' : line.substring(colon + 1);
          data.add(value.startsWith(' ') ? value.substring(1) : value);
        },
      ),
    );
  }
}

/// 通知串流的一則（server/src/push.rs 的 Message::payload）。
@immutable
class PushNotice {
  const PushNotice({
    required this.title,
    required this.body,
    required this.tag,
    required this.url,
    this.badge,
    this.event = '',
    this.relayed = false,
  });

  /// 解析一則；不是 JSON、沒有標題時是 null（照舊的托管 App，不顯示）。沒有 tag 時給一個不重複的。
  static PushNotice? parse(String text) {
    final Map<Object?, Object?> json;
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) return null;
      json = decoded;
    } on FormatException {
      return null;
    }
    final title = json['title'];
    if (title is! String) return null;
    String text0(String key) => switch (json[key]) {
      final String value => value,
      _ => '',
    };
    final tag = text0('tag');
    return PushNotice(
      title: title,
      body: text0('body'),
      tag: tag.isEmpty ? 'tap-code-${DateTime.now().microsecondsSinceEpoch}' : tag,
      url: switch (json['url']) {
        final String url when url.isNotEmpty => url,
        _ => '/',
      },
      badge: switch (json['badge']) {
        final num badge => badge.toInt(),
        _ => null,
      },
      event: text0('event'),
      relayed: json['relayed'] == true,
    );
  }

  final String title;
  final String body;

  /// 同一個會話同一個 tag：新的通知取代舊的（系統通知的識別碼）。從連上的其他伺服器轉來的是 `<那台的 ID>:<tag>`。
  final String tag;

  /// `/#/s/<會話>`；這一輪完成的帶 `?result`；共享資料夾的是 `/#/pool/…`；額度提醒、測試通知是 `/`。
  final String url;

  /// 卡在你身上的會話數（程序坞圖示上的數字）；額度提醒、測試通知沒有。
  final int? badge;

  /// needs_you、finished、quota、shared_folder、test（更早的後端沒寫）。
  final String event;

  /// 從連上的其他伺服器轉來的：回應要經那台，通知上不加「允许」「拒绝」。
  final bool relayed;

  /// 通知是哪個會話的（與要不要打開交付卡）；沒有會話的是 null。
  SessionRoute? get route => notificationRoute(url);

  /// 等你的會話（不是這一輪完成的）：要問一次會話清單，看能不能在通知上直接決定。轉來的不算。
  String? get waitingSession {
    final route = this.route;
    return relayed || route == null || route.result ? null : route.session;
  }
}

/// 通知上能直接「允许」「拒绝」的請求：單純的權限請求。CLI 的提問要選答案、計畫要看完內容、要替你在終端裡選的（Codex 的提問）
/// 都不行，點通知打開會話處理（macos/Sources/TapCode/Backend.swift 的 Waiting.decidable）。終端畫面審批（agy）要帶頁面的
/// 輸入權才能替你按鍵，通知上沒有，也不行。
bool decidableApproval(Approval approval) =>
    approval.questions.isEmpty &&
    !approval.drive &&
    !approval.screen &&
    !approval.truncated &&
    approval.tool != 'ExitPlanMode';

/// 系統通知帶著的資料（點擊之後交回來）：哪一台伺服器（backendId）、通知的網址；能直接決定的另帶會話與請求。
Map<String, String> noticeInfo(PushNotice notice, String server, {String? session, String? approval}) => {
  'server': server,
  'url': notice.url,
  'session': ?session,
  'approval': ?approval,
};

/// 使用者在通知上的操作。
enum NoticeAction { open, allow, deny }

/// 點擊通知、按下通知上的按鈕（原生那一層交來的）。
@immutable
class NoticeTap {
  const NoticeTap(this.action, this.info, {this.title = ''});

  /// 平台通道的格式：`{action: open|allow|deny, title, info: {…}}`；看不懂的是 null。
  static NoticeTap? fromChannel(Object? raw) {
    if (raw is! Map) return null;
    final action = NoticeAction.values.where((action) => action.name == raw['action']).firstOrNull;
    if (action == null) return null;
    final info = raw['info'];
    return NoticeTap(
      action,
      {
        if (info is Map)
          for (final MapEntry(:key, :value) in info.entries)
            if (key is String && value is String) key: value,
      },
      title: switch (raw['title']) {
        final String title => title,
        _ => '',
      },
    );
  }

  final NoticeAction action;
  final Map<String, String> info;

  /// 通知的標題（回應沒有生效時，說明原因的那一則照用）。
  final String title;

  /// 發出通知的那台伺服器（backendId）。
  String get server => info['server'] ?? '';

  /// 點擊之後打開哪裡：那台伺服器的那個會話（跟點 Bark 通知的 tapcode:// 同一套「下一步」，見 logic/app_link.dart 的
  /// nextLinkStep），這一輪完成的直接看交付卡；共享資料夾的打開它的詳情；兩者都沒有的（額度提醒、測試通知）是 null，只把視窗
  /// 叫到前面。
  AppLink? get link {
    final url = info['url'] ?? '';
    final servers = [if (server.isNotEmpty) server];
    if (notificationPool(url) case final pool?) return AppLink.pool(pool, servers: servers);
    final route = notificationRoute(url);
    if (route == null) return null;
    return AppLink(session: route.session, servers: servers, result: route.result);
  }

  /// 按下「允许」「拒绝」的那個請求：會話與請求的 ID；不是能直接決定的通知時是 null。
  ({String session, String approval})? get decision {
    final session = info['session'] ?? '';
    final approval = info['approval'] ?? '';
    return session.isEmpty || approval.isEmpty ? null : (session: session, approval: approval);
  }
}

/// 通知上的「允许」「拒绝」沒有生效（已經在別處處理過、後端連不上）時，換上的那一則的內文。
String decisionFailure(bool allow, String reason) => '${allow ? '允许' : '拒绝'}未生效：$reason';
