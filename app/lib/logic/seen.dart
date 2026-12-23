// 「有新回复」與「在等你」。對應 web/src/seen.ts。
import '../api/models.dart';
import 'agent_kinds.dart';

/// 「有新回复」：CLI 做完一輪（變成空閒）之後，任何一台裝置都還沒看過這個會話。看過到哪裡
/// 記在後端（各裝置共用，用後端的時鐘）；還有排隊的訊息時不算，下一則馬上就會送出去。
bool isUnread(Session session) {
  final cli = session.cli;
  final seenAt = session.seenAt;
  return session.status == 'running' &&
      (session.hiddenAt ?? 0) == 0 &&
      cli != null &&
      cli.state == 'idle' &&
      seenAt != null &&
      cli.since > seenAt &&
      !session.queue.any((item) => item.state != 'failed');
}

// Claude Code 閒置一段時間會發「等你輸入」的通知：那是這一輪做完了，不是卡在你身上。
final _idleNotice = RegExp('waiting for your input', caseSensitive: false);

/// 終端提醒只是備援；CLI 明確回報的完成與工作狀態優先於沒有內容的響鈴。
bool attentionNeedsYou(Session session, Attention attention) {
  if (session.status != 'running' || (session.hiddenAt ?? 0) != 0) return false;
  final state = session.cli?.state;
  if (state == 'idle') return false;
  if (attention.kind == 'bell' && state != null && state != 'waiting') return false;
  return !_idleNotice.hasMatch('${attention.title ?? ''} ${attention.message ?? ''}');
}

/// 看過不代表已回應；保留本頁的提醒，但已被 CLI 狀態否定的舊提醒不能再被舊快照帶回。
({Attention? pending, int after}) reconcileAttention(Session session, Attention? pending, int after) {
  final incoming = session.activity?.attention;
  final latest = incoming != null && incoming.at >= (pending?.at ?? 0) ? incoming : pending;
  if (latest == null || latest.at <= after) return (pending: null, after: after);
  if (terminalLike(session.agent) || !attentionNeedsYou(session, latest)) {
    return (pending: null, after: latest.at > after ? latest.at : after);
  }
  return (pending: latest, after: after);
}

/// 真的卡在你身上（權限確認、提問），不是「做完了、等你下一步」那種通知。
bool needsYou(Session session) {
  final attention = session.activity?.attention;
  // 隱藏的會話已經結束（隱藏時先結束進程）；進程還在收尾的那一刻也不算。
  if (session.status != 'running' || (session.hiddenAt ?? 0) != 0) return false;
  // CLI 經 hook 交來、等你在頁面上決定的權限請求或提問：CLI 停在那裡等，一定是在等你。
  if (session.approval != null) return true;
  // CLI 自己說在等你（終端裡的權限確認、提問、啟動時的選擇）：看過了還沒回一樣在等你（會話欄那一列
  // 照樣寫「等你回应」，頂上那一區不能少了它）。
  if (session.cli?.state == 'waiting') return true;
  return attention != null && attentionNeedsYou(session, attention);
}
