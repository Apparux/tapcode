// 設定 → Agent 的設定頁共用的純函式：強度的寫法（web/src/agentConfig.ts 的 EFFORT_TEXT）。「名稱=值」的環境變數
// （web/src/agentLaunch.ts 的 parseEnv）在 lib/logic/agent_launch.dart（多组配置也用），這裡轉出去。改了就存的那一份在
// lib/state/config_doc.dart；各 CLI 的總覽每一列寫的摘要在 lib/cli/<id>_config.dart。測試在 test/logic/agent_config_test.dart。
export 'agent_launch.dart' show EnvVar, envName, parseEnv;

/// 強度的寫法（總覽的摘要用）；不認得的照原樣。
const effortText = <String, String>{
  'minimal': 'Minimal',
  'low': 'Low',
  'medium': 'Medium',
  'high': 'High',
  'xhigh': 'Extra high',
};
