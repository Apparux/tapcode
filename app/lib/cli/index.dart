// 接好的 CLI，照設定 → Agent、新会话頁的順序。對應 web/src/cli/index.ts 的 CLIS、cliOf、startArgs、fastSupported、
// fastByDefault。接一種新的 CLI：在這個資料夾加一個適配器、登記在這裡；框架的其他地方不比對 CLI 的 ID。
import '../api/models.dart' show AgentModels;
import 'agy.dart';
import 'claude.dart';
import 'codex.dart';
import 'options.dart';
import 'types.dart';

export 'options.dart';
export 'types.dart';

const List<CliAdapter> clis = [claude, codex, agy];

/// 這個 CLI 的適配器；終端與加進來的 CLI 沒有。
CliAdapter? cliOf(String? agent) =>
    agent == null || agent.isEmpty ? null : clis.where((cli) => cli.id == agent).firstOrNull;

/// 開始時要帶上的啟動參數（沒有適配器的不帶）。
List<String> startArgs(String? agent, StartOptions start) => cliOf(agent)?.options?.startArgs(start) ?? const [];

/// 這個模型能不能開快速模式；不知道（沒有適配器、讀不到清單）傳回 null。
bool? fastSupported(String agent, AgentModels? list, String model) => cliOf(agent)?.options?.fastSupported(list, model);

/// 新會話不指定速度時是不是快速（照 CLI 自己的設定）。
bool fastByDefault(String agent, AgentModels? list, String model) =>
    cliOf(agent)?.options?.fastByDefault(list, model) ?? false;
