// 收起的會話欄那一排（電腦版，pages/sidebar_rail.dart）中間列的會話。對應 web/src/rail.ts：
// 參考 Edge 收起的垂直分頁只露圖示、置頂的排最上面，以及 Slack、Discord 側欄的狀態徽章——收著也看得出哪個
// 在工作、哪個在等你，點了切過去。
import 'dart:math';

import 'package:flutter/widgets.dart' show StringCharacters;

import '../api/models.dart';
import 'seen.dart';
import 'session_list.dart';
import 'stable_sort.dart';

/// 還在跑的會話排在置頂的後面：在等你的、在工作的、有新回覆的先，其餘照最近有動靜的。
int _urgency(Session session, String? activeId) {
  if (needsYou(session)) return 0;
  final state = session.cli?.state;
  if (state == 'busy' || state == 'background') return 1;
  if (session.id != activeId && isUnread(session)) return 2;
  return 3;
}

int _lastMoved(Session session) => max(max(session.lastOutputAt ?? 0, session.cli?.since ?? 0), session.createdAt);

final _wide = RegExp(r'[\u2e80-\u9fff\uac00-\ud7af\uf900-\ufaff\uff00-\uffef]');

/// 收起那一排裡、圖示下面寫的短名：漢字開頭的取前兩個字，其他的取第一個詞的前三個字母（同一種 CLI 的圖示長得一樣，
/// 靠它分得出是哪一個會話）。表情與組合字當成一個字。
String railShort(String title) {
  final clean = title.trim().replaceFirst(RegExp(r'^[\s\p{P}\p{S}]+(?=\S)', unicode: true), '');
  final text = clean.isEmpty ? title.trim() : clean;
  if (text.isEmpty) return '';
  final wide = _wide.hasMatch(text.characters.first);
  final word = wide ? text : text.split(RegExp(r'[\s/_\-.:：，,]')).first;
  return word.characters.take(wide ? 2 : 3).toString();
}

/// 那一排要列的會話：置頂的（照置頂的先後），接著還在跑的；看著的那一個不在裡面時也放進去（看得出現在在哪）。
/// 被「恢復」取代的、隱藏的、附屬終端與「顺便问」不列（會話欄裡也不單獨成列）。
List<Session> railSessions(List<Session> sessions, String? activeId) {
  final listed = [
    for (final session in visibleSessions(sessions, activeId))
      if (session.parent == null && !session.aside) session,
  ];
  final pinned = [
    for (final session in listed)
      if (session.pinnedAt != null) session,
  ]..sortStable((a, b) => b.pinnedAt!.compareTo(a.pinnedAt!));
  final running =
      [
        for (final session in listed)
          if (session.pinnedAt == null && (session.status == 'running' || session.id == activeId)) session,
      ]..sortStable((a, b) {
        final urgency = _urgency(a, activeId) - _urgency(b, activeId);
        return urgency != 0 ? urgency : _lastMoved(b).compareTo(_lastMoved(a));
      });
  return [...pinned, ...running];
}
