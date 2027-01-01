// 上下文用了多少：狀態列最右邊的實心圓與百分比（點開的小框也照它寫）。
// 統計口徑：
// - 總大小（window）優先序：① 會話自訂上下文上限 → ② CLI 即時／同模型過期 statusLine 的 context_window_size
//   或 status.contextWindow → ③ 模型目錄（AgentModels 匹配模型或 defaults.contextWindow）→ ④ 模型名稱／用量兜底。
// - 已用大小（tokens）：Claude Code statusLine 的 total_input_tokens 是整場多輪累計，當下視窗佔用優先取
//   current_usage（input + cacheRead + cacheWrite），缺省或為 0 時按 used_percentage × rawWindow 推算；
//   Antigravity 維持原 total_input_tokens。生效分母與原始視窗不同時依 tokens / window 重算百分比，保持一致。
import 'dart:math' as math;

import '../api/models.dart' show AgentModels, Json;
import 'transcript.dart' show CliStatus, ContextParts, bareModel;

/// JS 的 Math.round：剛好一半時往正無限大進位。
int _round(num value) {
  final down = value.floor();
  return value - down >= 0.5 ? down + 1 : down;
}

int? _int(Object? value) => value is num ? value.toInt() : null;

int? _posInt(int? value) => value != null && value > 0 ? value : null;

/// 格式化上下文視窗檔位（例如 `200000` → `200K`、`272000` → `272K`、`1000000` → `1M`）。
String formatContextWindow(int tokens) {
  if (tokens >= 1000000 && tokens % 1000000 == 0) return '${tokens ~/ 1000000}M';
  if (tokens >= 1000000) return '${(tokens / 1000000).toStringAsFixed(1)}M';
  if (tokens >= 1000 && tokens % 1000 == 0) return '${tokens ~/ 1000}K';
  if (tokens >= 1000) return '${(tokens / 1000).round()}K';
  return '$tokens';
}

/// 常見的上下文上限預設檔位。
const contextWindowPresets = <int>[200000, 500000, 1000000];

class ContextDetail {
  const ContextDetail({required this.percent, required this.tokens, required this.window, this.parts, this.at});

  final int percent;
  final int tokens;
  final int window;

  /// 最近一次請求的組成；紀錄裡沒有時省略。
  final ContextParts? parts;

  /// 來自 statusLine 的時間（毫秒）；來自對話紀錄時省略。
  final int? at;
}

final _wideSuffix = RegExp(r'\[1m\]$', caseSensitive: false);
final _wideModelPattern = RegExp(
  r'(\[1m\]|\b1m\b|opus[-_\s]?4[-._]6|opus[-_\s]?5|sonnet[-_\s]?5)',
  caseSensitive: false,
);

String _bareKey(String value) => bareModel(value.trim()).replaceFirst(_wideSuffix, '').toLowerCase();

({String? id, String? name}) _modelHint(Json? line, CliStatus? status) {
  final info = line?['model'];
  final lineId = info is Map && info['id'] is String ? (info['id'] as String).trim() : null;
  final lineName = info is Map && info['display_name'] is String ? (info['display_name'] as String).trim() : null;
  final id = (lineId != null && lineId.isNotEmpty) ? lineId : status?.model?.trim();
  final name = (lineName != null && lineName.isNotEmpty) ? lineName : status?.modelName?.trim();
  return (id: id != null && id.isNotEmpty ? id : null, name: name != null && name.isNotEmpty ? name : null);
}

/// 從模型目錄匹配當前模型的 `contextWindow`，無匹配時退回 `defaults.contextWindow`。
int? modelCatalogContextWindow(AgentModels? catalog, {String? modelId, String? modelName}) {
  if (catalog == null) return null;
  final keys = <String>{
    if (modelId != null && modelId.trim().isNotEmpty) ...[modelId.trim().toLowerCase(), _bareKey(modelId)],
    if (modelName != null && modelName.trim().isNotEmpty) ...[modelName.trim().toLowerCase(), _bareKey(modelName)],
  };
  if (keys.isNotEmpty) {
    for (final item in catalog.models) {
      final win = _posInt(item.contextWindow);
      if (win == null) continue;
      final candidates = <String>{
        item.id.trim().toLowerCase(),
        _bareKey(item.id),
        item.name.trim().toLowerCase(),
        if (item.resolved != null && item.resolved!.trim().isNotEmpty) ...[
          item.resolved!.trim().toLowerCase(),
          _bareKey(item.resolved!),
        ],
      };
      if (candidates.any(keys.contains)) return win;
    }
  }
  return _posInt(catalog.defaults?.contextWindow);
}

/// 模型名稱／用量兜底視窗大小：模型名含 `1M`／`[1m]`／`opus-4-6`／`opus-5` 為 1M，否則超過 200K 為 1M、其餘 200K。
int fallbackContextWindow(int tokens, {String? modelId, String? modelName}) {
  if ((modelId != null && _wideModelPattern.hasMatch(modelId)) ||
      (modelName != null && _wideModelPattern.hasMatch(modelName))) {
    return 1000000;
  }
  return tokens > 200000 ? 1000000 : 200000;
}

/// 推算不套用會話自訂覆寫時的模型原生視窗大小（供 UI 顯示「自动 1M／自动 272K／自动 200K」）。
/// 當 statusLine 的 `context_window_size` 由 `used_percentage` 推算（含 `raw_context_window_size`）且已反映
/// 會話自訂上限時，該值即為覆寫值而非預設自動上限，回傳 `null` 讓按鈕僅顯示「自动」。
int? nativeContextWindow({
  Json? line,
  CliStatus? status,
  Json? staleLine,
  int? sessionContextWindow,
  AgentModels? models,
}) {
  final overrideWindow = _posInt(sessionContextWindow);
  final activeUsage = (line ?? staleLine)?['context_window'];
  if (overrideWindow != null && activeUsage is Map && activeUsage['raw_context_window_size'] != null) {
    final activeWindow = _posInt(_int(activeUsage['context_window_size']));
    if (activeWindow == overrideWindow) return null;
  }
  final usage = line?['context_window'];
  final liveWindow = usage is Map ? _posInt(_int(usage['context_window_size'])) : null;
  if (liveWindow != null) return liveWindow;
  final stale = _posInt(statusLineWindow(staleLine, status));
  if (stale != null) return stale;
  final recorded = _posInt(status?.contextWindow);
  if (recorded != null) return recorded;
  final hint = _modelHint(line ?? staleLine, status);
  final fromCatalog = modelCatalogContextWindow(models, modelId: hint.id, modelName: hint.name);
  if (fromCatalog != null) return fromCatalog;
  if ((hint.id != null && _wideModelPattern.hasMatch(hint.id!)) ||
      (hint.name != null && _wideModelPattern.hasMatch(hint.name!))) {
    return 1000000;
  }
  return null;
}

/// 上下文用量：statusLine 比紀錄即時，有就用；否則用對話紀錄最近一次回覆的用量。
/// `line` 是後端給的 statusLine（JSON，呼叫端只傳一小時內的）；`staleLine` 是原本那份（可能已過期，只沿用同模型視窗）。
ContextDetail? contextDetail([Json? line, CliStatus? status, Json? staleLine]) =>
    contextDetailFor(line: line, status: status, staleLine: staleLine);

/// 帶單會話覆蓋上限與模型目錄的上下文用量計算。
/// [sessionContextWindow] 是使用者為該會話設定的上下文上限（最優先）；[models] 是該 CLI 的模型目錄。
ContextDetail? contextDetailFor({
  Json? line,
  CliStatus? status,
  Json? staleLine,
  int? sessionContextWindow,
  AgentModels? models,
}) {
  final overrideWindow = _posInt(sessionContextWindow);
  final usage = line?['context_window'];
  final rawWindow = usage is Map ? _posInt(_int(usage['context_window_size'])) : null;
  if (usage is Map && usage['used_percentage'] is num && rawWindow != null) {
    final current = usage['current_usage'];
    final parts = current is Map
        ? ContextParts(
            input: _int(current['input_tokens']) ?? 0,
            cacheRead: _int(current['cache_read_input_tokens']) ?? 0,
            cacheWrite: _int(current['cache_creation_input_tokens']) ?? 0,
            output: _int(current['output_tokens']) ?? 0,
          )
        : null;
    final usedPct = usage['used_percentage'] as num;
    final isClaude = line?['product'] == null;
    final currentSum = parts != null ? parts.input + parts.cacheRead + parts.cacheWrite : 0;
    final int tokens;
    if (isClaude) {
      // Claude Code 的 total_input_tokens 為整場累計，不代表當前視窗佔用；優先取 current_usage 總和，缺省時按比例推算。
      tokens = currentSum > 0 ? currentSum : math.max(0, _round((usedPct * rawWindow) / 100));
    } else {
      // Antigravity 等帶 product 欄位的 CLI 維持 total_input_tokens。
      tokens = _int(usage['total_input_tokens']) ?? currentSum;
    }
    final window = overrideWindow ?? rawWindow;
    final percent = window != rawWindow
        ? math.min(100, math.max(0, _round((tokens / window) * 100)))
        : (isClaude && currentSum > 0
              ? math.min(100, math.max(0, _round((tokens / window) * 100)))
              : math.min(100, math.max(0, _round(usedPct))));
    return ContextDetail(percent: percent, tokens: tokens, window: window, parts: parts, at: _int(line?['at']));
  }

  final tokens = status?.contextTokens;
  if (tokens == null || tokens <= 0) return null;
  final hint = _modelHint(staleLine, status);
  final window =
      overrideWindow ??
      _posInt(statusLineWindow(staleLine, status)) ??
      _posInt(status?.contextWindow) ??
      modelCatalogContextWindow(models, modelId: hint.id, modelName: hint.name) ??
      fallbackContextWindow(tokens, modelId: hint.id, modelName: hint.name);
  final share = (tokens / window) * 100;
  return ContextDetail(
    percent: share.isFinite ? math.min(100, math.max(0, _round(share))) : 100,
    tokens: tokens,
    window: window,
    parts: status?.contextUsage,
  );
}

/// 過期 statusLine 的視窗大小：閒置超過一小時，statusLine 的用量不再算數，但視窗是模型的屬性，不會過期。
/// 例如 Opus 5.5 原生就是 1M，模型代號不帶 `[1m]`，紀錄只能猜成 20 萬，601K 就顯示成 100%。同一個模型（比的時候
/// 去掉 `[1m]`：紀錄寫的是 API 的模型代號，不帶它）或紀錄還沒有模型時沿用；換了模型、statusLine 沒寫模型時不沿用。
int? statusLineWindow(Json? line, CliStatus? status) {
  final usage = line?['context_window'];
  final window = usage is Map ? _int(usage['context_window_size']) : null;
  if (window == null || window <= 0) return null;
  final recorded = status?.model?.trim() ?? '';
  if (recorded.isEmpty) return window;
  final info = line?['model'];
  final id = info is Map && info['id'] is String ? (info['id'] as String).trim() : '';
  String bare(String model) => model.replaceFirst(_wideSuffix, '').toLowerCase();
  return id.isNotEmpty && bare(id) == bare(recorded) ? window : null;
}
