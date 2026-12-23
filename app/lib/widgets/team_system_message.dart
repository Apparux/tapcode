// 統籌頁、成員會話與一般會話共用的 Tap-Code 系統訊息辨識與呈現（從 team_lead.dart 抽出共用）：
// 整則由 Tap-Code 發送的系統訊息（角色說明已更新、團隊規則已更新、資源提醒、驗證結果、團隊通知、續段等）與使用者對話氣泡分開顯示，
// 前言接正文（「以下是用户的消息：」或成員的「以下是本次的消息：」之後）則保留正文氣泡並將前言折疊於氣泡下方。
import 'package:flutter/widgets.dart';

import '../logic/team_session.dart';
import '../logic/transcript.dart' show MessageOrigin, UserItem;
import '../pages/session/conversation.dart' show ChatUserView;
import '../pages/team/team_notice.dart' show TeamNoticeCard, TeamNoticeEntry, TeamPrefaceNote;

/// 依已解析的 [prompt] 建構對話中的 [ChatUserView]：
/// - 交接包（`handoff`）與通知／驗證／看守／評價請求（`notice`）：以 [TeamNoticeCard] 呈現（來源「团队发送」）。
/// - 前言＋正文（`withPreface`）：氣泡保留正文，下方附加折疊的 [TeamPrefaceNote]（來源「团队随你的消息发送」）。
/// - 整則系統說明（`preface`）：
///   - [standaloneAsCard] 為 false（統籌頁既有行為）：沿用 [TeamPrefaceNote]（「团队发送」）；
///   - [standaloneAsCard] 為 true（成員／一般會話）：畫成預設收合的 [TeamNoticeCard]（標題寫明種類，附帶段落逐行預設收起可展開，「原文」照舊保留）。
ChatUserView buildTeamSystemUserView({
  required UserItem item,
  required LeaderPrompt prompt,
  required String text,
  required List<TeamNoticeEntry> entries,
  required bool markdown,
  required ValueChanged<String> onReveal,
  ValueChanged<String>? onFile,
  bool standaloneAsCard = false,
}) {
  if (prompt.kind == LeaderPromptKind.handoff) {
    final handoffText = prompt.preface ?? item.text;
    final handoffEntries = entries.isNotEmpty
        ? entries
        : <TeamNoticeEntry>[(item: teamHandoffNoticeItem(handoffText), title: null, key: null)];
    return (
      text: null,
      above: null,
      below: null,
      replace: TeamNoticeCard(
        key: ValueKey('handoff:${item.key}'),
        label: prompt.label,
        title: '团队交接包',
        source: '团队发送',
        entries: handoffEntries,
        text: handoffText,
        markdown: true,
        onReveal: onReveal,
        onFile: onFile,
      ),
    );
  }
  if (prompt.kind == LeaderPromptKind.notice) {
    return (
      text: null,
      above: null,
      below: null,
      replace: TeamNoticeCard(
        key: ValueKey('notice:${item.key}'),
        label: prompt.label,
        title: prompt.standaloneTitle,
        source: '团队发送',
        entries: entries,
        text: text,
        markdown: markdown,
        onReveal: onReveal,
        onFile: onFile,
      ),
    );
  }
  if (prompt.kind == LeaderPromptKind.preface && standaloneAsCard) {
    // 附帶可展開的規則／說明段落（含單段「团队规则」「团队规则已更新」「角色说明」「角色说明已更新」「团队说明」）保留摘要列
    // 供預設收起、點擊展開閱讀；非可展開的單段提示（例如「资源提醒」）標頭已寫明種類，不重複列出同名列。
    final hasExpandable = entries.any((e) => e.item.content != null && e.item.content!.isNotEmpty);
    final cardEntries = (entries.length > 1 || hasExpandable) ? entries : const <TeamNoticeEntry>[];
    final title = prompt.standaloneTitle;
    return (
      text: null,
      above: null,
      below: null,
      replace: TeamNoticeCard(
        key: ValueKey('system:${item.key}'),
        label: title,
        title: title,
        source: '团队发送',
        entries: cardEntries,
        text: text,
        initialOpen: false,
        markdown: markdown,
        onReveal: onReveal,
        onFile: onFile,
      ),
    );
  }
  final note = TeamPrefaceNote(
    key: ValueKey('preface:${item.key}'),
    label: prompt.label,
    text: text,
    entries: entries,
    source: prompt.kind == LeaderPromptKind.preface || (item.origin?.isTapCode ?? false) ? '团队发送' : '团队随你的消息发送',
    markdown: markdown,
    onReveal: onReveal,
    onFile: onFile,
  );
  if (prompt.kind == LeaderPromptKind.preface) return (text: null, above: null, below: null, replace: note);
  // 小標放在泡泡下面（跟「发给 @成员」同一個位置）：放上面時捲到頂端會被右上角的搜尋圓鈕蓋住（手機 390 寬）。
  return (text: prompt.body, above: null, below: note, replace: null);
}

/// 成員會話與一般會話共用的使用者項目呈現：若事件已帶後端標明的 `item.origin` 直接依它呈現；
/// 沒有 `origin` 時退回 [leaderPrompt] 文字辨識（含 `strictSystem` 保護）。
/// 使用者自行輸入或非系統訊息時回傳 null，照原樣畫成使用者氣泡。
ChatUserView? sessionSystemUserItem(UserItem item, {bool Function(String body)? typed, ValueChanged<String>? onFile}) {
  final origin = item.origin;
  final prompt = leaderPrompt(
    item.text,
    origin: origin,
    typed: origin == null ? typed : null,
    hasImages: (item.images ?? 0) > 0,
    allowMemberLine: true,
    strictSystem: true,
  );
  if (prompt.kind == LeaderPromptKind.plain) return null;
  final text = prompt.kind == LeaderPromptKind.notice || prompt.kind == LeaderPromptKind.handoff
      ? prompt.preface ?? item.text
      : prompt.preface ?? '';
  List<TeamNoticeEntry> entries;
  if (prompt.kind == LeaderPromptKind.handoff) {
    entries = <TeamNoticeEntry>[(item: teamHandoffNoticeItem(text), title: null, key: null)];
  } else {
    var parsed = teamNoticeItems(text, sections: prompt.sections, allowMemberLine: true);
    if (parsed.isEmpty && prompt.kind == LeaderPromptKind.notice && origin?.preface != null) {
      parsed = teamNoticeItems(origin!.preface!.body, allowMemberLine: true);
    }
    entries = [for (final notice in parsed) (item: notice, title: null, key: null)];
  }
  return buildTeamSystemUserView(
    item: item,
    prompt: prompt,
    text: text,
    entries: entries,
    markdown: isMarkdownNoticeText(text),
    onReveal: (_) {},
    onFile: onFile,
    standaloneAsCard: true,
  );
}

/// 成員會話與一般會話的輪次導覽文字：有 `origin` 時直接依結構化來源與前言正文產生；
/// 無 `origin` 時退回文字辨識。前言＋正文時只顯示正文，整則系統訊息顯示標題或小標，使用者自行輸入則原樣顯示。
String sessionSystemRailText(String text, {MessageOrigin? origin, bool Function(String body)? typed}) {
  final prompt = leaderPrompt(
    text,
    origin: origin,
    typed: origin == null ? typed : null,
    allowMemberLine: true,
    strictSystem: true,
  );
  return switch (prompt.kind) {
    LeaderPromptKind.plain => text,
    LeaderPromptKind.withPreface => prompt.body,
    LeaderPromptKind.preface => prompt.standaloneTitle,
    LeaderPromptKind.notice || LeaderPromptKind.handoff => prompt.label,
  };
}
