// 設定 → Agent 裡每個 CLI 自己的設定：總覽「设置」那幾列與點進去的小頁面，照它自己的設定檔改（見各 CLI 的
// `<id>_pages.dart` 與適配器的 settingsDoc）。對應 web/src/cli/pages.tsx 的 PageProps、SettingsPages 與登記（「权限」那
// 幾頁在 pages.dart）。設定頁照這裡畫，不比對 CLI 的 ID；接新的 CLI 時在這裡登記它的那一份，沒有的就只列它的設定檔。
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart' show Json;
import '../state/config_doc.dart';
import 'agy_pages.dart';
import 'claude_pages.dart';
import 'codex_pages.dart';

/// 小頁面拿到的：設定檔、那台的請求、CLI 現在的設定（後端讀的 `GET /agents/{id}/current`）、打開設定檔原文。
class PageProps {
  const PageProps({required this.doc, required this.api, this.current, required this.onEditFile, this.editFileFrom});

  final ConfigDoc doc;
  final Api api;
  final Json? current;
  final VoidCallback onEditFile;

  /// 從這一頁推入的下一層打開原文（帶那一層的 context：電腦上推入後這一頁已收起）。
  final ValueChanged<BuildContext>? editFileFrom;
}

/// 總覽「设置」的一列：名稱、現在的值、點了進哪一頁（lib/pages/settings/agent_detail.dart 的 agentPages 的鍵）。
typedef SettingsRow = ({String label, String value, String page});

abstract class SettingsPages {
  const SettingsPages();

  /// 總覽「设置」那幾列；還在讀時傳回 null。
  List<SettingsRow>? rows(ConfigDoc doc, Json? current);

  /// 設定檔讀不懂時的原因（沒問題是空字串）。
  String broken(ConfigDoc doc) => '';

  /// 小頁面（鍵是 agentPages 的鍵）。
  Map<String, Widget Function(PageProps props)> get pages;
}

final _pages = <String, SettingsPages>{
  'claude': const ClaudePages(),
  'codex': const CodexPages(),
  'agy': const AgyPages(),
};

/// 這個 CLI 自己的設定頁；沒有的（終端、加進來的 CLI）傳回 null。
SettingsPages? settingsPagesOf(String agent) => _pages[agent];
