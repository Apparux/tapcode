// 「管理会话」總覽每一列寫的（見 lib/pages/session_manage.dart）：名稱怎麼存、設定檔有什麼、用了多少。對應
// web/src/sessionManage.ts，與它用到的 web/src/details.ts 的 headStatus（頂上那一行狀態）、WorktreeSheets.tsx 的
// worktreeDeleteNote；測試在 test/logic/session_manage_test.dart（搬自 web/src/sessionManage.test.ts）。
import '../api/models.dart';
import 'agent_files.dart';
import 'format.dart';
import 'title.dart';
import 'usage.dart';

/// 頂上那一行狀態的語氣：要你處理、在忙、空著、已結束（`.manage-lead-status.is-*`）。
enum HeadTone { attention, busy, idle, ended }

/// 會話現在怎麼樣（details.ts 的 headStatus）：狀態點、一行字與語氣。已結束的寫退出碼；執行中的照會話欄第二行，空著的
/// 寫「空闲」。
({SessionState glyph, String text, HeadTone tone}) headStatus(Session session, int now) {
  final state = sessionState(session, now);
  if (session.status != 'running') {
    final code = session.exitCode;
    return (
      glyph: state,
      text: state == SessionState.exited && code != null && code != 0 ? '已结束 · 退出码 $code' : stateLabels[state]!,
      tone: HeadTone.ended,
    );
  }
  final row = rowStatus(session, now, false);
  // 正在重新連線模型服務：說明灰、照會話行那一句，不寫「空闲」。
  if (row != null && row.tone == RowTone.idle && retryText(session.cli) != null) {
    return (glyph: SessionState.running, text: row.text, tone: HeadTone.idle);
  }
  if (row?.tone == RowTone.attention) return (glyph: SessionState.attention, text: row!.text, tone: HeadTone.attention);
  if (row?.tone == RowTone.busy) return (glyph: SessionState.running, text: row!.text, tone: HeadTone.busy);
  final text = row?.text ?? '';
  return (glyph: SessionState.running, text: text.isNotEmpty ? '空闲 · $text' : '空闲', tone: HeadTone.idle);
}

/// 刪除會話的確認裡加的一句（WorktreeSheets.tsx 的 worktreeDeleteNote）：還在用的 worktree 與分支會留著。
String worktreeDeleteNote(Session session) {
  final worktree = session.worktree;
  return worktree != null && worktree.removedAt == null
      ? 'worktree ${worktree.name} 和分支 ${worktree.branch} 会留在项目里，要删除先用「删除 worktree…」。'
      : '';
}

/// CLI 給的標題（不算自己取的名稱）。
String cliTitle(Session session) => displayTitle(session, named: false);

/// 名稱欄送出的值：跟現在一樣不送（`unchanged` 是 true）；清空了、或寫得跟 CLI 的標題一樣是改回 CLI 的標題（`name` 是
/// null，之後跟著 CLI 的標題變）；其他的是新的名稱（最多 100 個字）。網頁端用 undefined 表示不送。
({bool unchanged, String? name}) nameChange(String input, Session session) {
  final trimmed = input.trim();
  final text = trimmed.runes.length > 100 ? String.fromCharCodes(trimmed.runes.take(100)) : trimmed;
  final current = (session.name?.trim() ?? '').isEmpty ? null : session.name!.trim();
  if (text.isEmpty || text == cliTitle(session)) {
    return current != null ? (unchanged: false, name: null) : (unchanged: true, name: null);
  }
  return text == current ? (unchanged: true, name: null) : (unchanged: false, name: text);
}

/// 總覽「项目里的设置文件」那一列：已經有的是哪幾個。
String filesSummary(List<AgentFile> files) {
  final existing = [
    for (final file in files)
      if (file.exists) file.label,
  ];
  if (existing.isEmpty) return '都还没有，点了新建';
  if (existing.length <= 2) return existing.join('、');
  return '${existing.take(2).join('、')} 等 ${existing.length} 个';
}

/// 總覽「用量」那一列：估算的花費與 token 數；還沒有用量時是空的。
String usageSummary(SessionUsageReport? report) {
  if (report == null) return '';
  final tokens = totalTokens(report.total);
  if (tokens == 0) return '';
  final cost = report.total.costUsd;
  return [
    if (cost != null) '${formatUsd(cost)}${report.costPartial ? '+' : ''}',
    '${formatTokens(tokens)} tokens',
  ].join(' · ');
}
