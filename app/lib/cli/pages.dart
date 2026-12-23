// 各 CLI 在「管理会话 → 权限」的幾頁（規則在哪幾處、各有幾條，點進去看、改）。對應 web/src/cli/pages.tsx 的 RulesProps、
// RulesPages 與登記（設定 → Agent 的小頁面做設定頁時再搬）。框架照這裡畫，不比對 CLI 的 ID；接新的 CLI 時在這裡登記它的
// 那一份，沒有的不列「权限」。
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/agent_files.dart';
import '../state/config_doc.dart';
import '../state/session_settings.dart';
import 'agy.dart';
import 'agy_rules.dart';
import 'claude.dart';
import 'claude_rules.dart';
import 'codex.dart';
import 'codex_rules.dart';

/// 「权限」那幾頁拿到的：會話所屬那台的請求（其他伺服器的經本機後端轉過去）、會話、會話等級的設定（專案裡的設定檔
/// 清單、本會話允許的規則）、打開「权限」底下的一頁（[RulesPages.subpages] 的鍵）、打開一個設定檔的原文，與這一疊頁面
/// 共用的設定檔。
class RulesProps {
  const RulesProps({
    required this.api,
    required this.session,
    required this.state,
    required this.open,
    required this.onEditFile,
    required this.docs,
  });

  final Api api;
  final Session session;
  final SessionSettingsState state;
  final ValueChanged<String> open;
  final ValueChanged<AgentFile> onEditFile;
  final DocCache docs;
}

/// 管理會話的「权限」：總覽那一列（寫著現在有什麼，點了打開「权限」）、「权限」那一頁、底下的幾頁（名稱與內容）。
abstract class RulesPages {
  const RulesPages();

  Widget entry(RulesProps props, VoidCallback onOpen);
  Widget page(RulesProps props);
  Map<String, ({String title, Widget Function(RulesProps props) render})> get subpages => const {};
}

final _rules = <String, RulesPages>{
  claude.id: const ClaudeRules(),
  codex.id: const CodexRules(),
  agy.id: const AgyRules(),
};

/// 這個 CLI 的「权限」；沒有的（終端、加進來的 CLI）傳回 null。
RulesPages? rulesPagesOf(String agent) => _rules[agent];
