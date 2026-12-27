// 會話標題。對應 web/src/connection.ts 的 displayTitle（與它用的 genericTitle）。
import '../api/models.dart';
import 'agent_kinds.dart';

// CLI 沒有給對話主題時設的通用終端標題（「✳ Claude Code」「codeSpace」這類），不當成標題。
bool _genericTitle(String title) =>
    clis.any((cli) => cli.titles.any((name) => name.toLowerCase() == title.toLowerCase()));

// 終端標題前面轉動中的狀態符號（✳、⠋ 這類）與空白：去掉，避免清單閃動。
final _statusMarks = RegExp(r'^[\s\u2000-\u2bff\u{1f300}-\u{1faff}]+', unicode: true);

// 終端標題後面的「 | 目錄」。
final _directory = RegExp(r'\s+\|\s+[^|]+$');

/// 會話標題：你取的名字 → 對話主題 → CLI 的終端標題（去掉狀態符號與目錄）→ 未命名。
/// 使用者取的名稱優先，其次是 CLI 自己設定的終端標題（去掉轉動中的狀態符號前綴，避免清單閃動）。
/// [named] 是 false 時不算你取的名字（「管理会话」寫的 CLI 的標題，網頁端的 `displayTitle({ ...session, name: null })`）。
String displayTitle(Session session, {bool named = true}) {
  final name = named ? session.name?.trim() ?? '' : '';
  if (name.isNotEmpty) return name;
  final topic = session.topic?.trim() ?? '';
  if (topic.isNotEmpty) return topic;
  var title = session.terminalTitle?.replaceFirst(_statusMarks, '').trim() ?? '';
  // 終端與加進來的 CLI：照終端標題，沒有時用開的時候的「項目 · CLI」。
  if (terminalLike(session.agent)) return title.isNotEmpty ? title : session.title;
  // Codex 的終端標題是「主題 | 目錄」。
  title = title.replaceFirst(_directory, '').trim();
  final project = session.title.split(' · ')[0];
  if (title.isEmpty || _genericTitle(title) || title == project) return '未命名对话';
  return title;
}

/// 團隊成員會話的短標題：標題是「團隊名稱-成員名稱」時只留後半（會話欄也只寫成員名稱）；你改過名字、對不上時是 null。
String? memberTitle(String title, String? team) {
  if (team == null || team.isEmpty || !title.startsWith('$team-')) return null;
  final rest = title.substring(team.length + 1).trim();
  return rest.isEmpty ? null : rest;
}
