// 搬自 web/src/contextPanel.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart' show AgentDefaults, AgentModel, AgentModels, Json;
import 'package:tap_code/logic/context_detail.dart';
import 'package:tap_code/logic/transcript.dart';

/// 網頁端測試的 toEqual：把 ContextDetail 攤成可以比的值。
List<Object?> flat(ContextDetail? detail) => detail == null
    ? [null]
    : [
        detail.percent,
        detail.tokens,
        detail.window,
        detail.parts == null
            ? null
            : [detail.parts!.input, detail.parts!.cacheRead, detail.parts!.cacheWrite, detail.parts!.output],
        detail.at,
      ];

void main() {
  group('contextDetail', () {
    test('statusLine 較即時，用它的百分比、視窗與最近一次請求', () {
      final detail = contextDetail({
        'at': 1000,
        'context_window': {
          'used_percentage': 15.2,
          'context_window_size': 1000000,
          'total_input_tokens': 152000,
          'current_usage': {
            'input_tokens': 2000,
            'cache_read_input_tokens': 140000,
            'cache_creation_input_tokens': 10000,
            'output_tokens': 900,
          },
        },
      }, CliStatus(contextTokens: 1, contextWindow: 200000));
      // { percent: 15, tokens: 152_000, window: 1_000_000, parts: { input: 2000, cacheRead: 140_000,
      //   cacheWrite: 10_000, output: 900 }, at: 1000 }
      expect(flat(detail), [
        15,
        152000,
        1000000,
        [2000, 140000, 10000, 900],
        1000,
      ]);
    });

    test('沒有 statusLine 時用對話紀錄最近一次回覆的用量', () {
      final parts = ContextParts(input: 10, cacheRead: 3000, cacheWrite: 200, output: 50);
      final detail = contextDetail(null, CliStatus(contextTokens: 3210, contextWindow: 200000, contextUsage: parts));
      // { percent: 2, tokens: 3210, window: 200_000, parts }
      expect(flat(detail), [2, 3210, 200000, isNotNull, null]);
      expect(detail!.parts, same(parts));
      expect(contextDetail(null, CliStatus()), isNull);
    });
  });

  // 閒置超過一小時，呼叫端不再傳 statusLine 的用量（freshStatusLine 是 null），但視窗仍是模型的屬性。
  group('過期的 statusLine 沿用視窗大小', () {
    Json stale(String? model, {int window = 1000000}) => {
      'at': 1000,
      if (model != null) 'model': {'id': model, 'display_name': 'Opus 5.5'},
      'context_window': {'used_percentage': 30.0, 'context_window_size': window, 'total_input_tokens': 300000},
    };
    // 後端從紀錄只能猜成 20 萬：601K／200K 原本顯示 100%。
    CliStatus recorded([String? model = 'claude-opus-5-5']) =>
        CliStatus(model: model, contextTokens: 601000, contextWindow: 200000);

    test('同一個模型：用量照紀錄，視窗照 statusLine', () {
      expect(flat(contextDetail(null, recorded(), stale('claude-opus-5-5'))), [60, 601000, 1000000, null, null]);
    });

    test('statusLine 的代號帶 [1m]、紀錄不帶時算同一個模型', () {
      expect(contextDetail(null, recorded(), stale('claude-opus-5-5[1m]'))!.window, 1000000);
    });

    test('紀錄還沒有模型時沿用', () {
      expect(contextDetail(null, recorded(null), stale('claude-opus-5-5'))!.window, 1000000);
    });

    test('模型不同、statusLine 沒寫模型時不沿用，照紀錄', () {
      expect(flat(contextDetail(null, recorded(), stale('claude-sonnet-5-5'))), [100, 601000, 200000, null, null]);
      expect(contextDetail(null, recorded(), stale(null))!.window, 200000);
    });

    test('一小時內的 statusLine 照舊整份用它', () {
      final line = stale('claude-opus-5-5');
      expect(flat(contextDetail(line, recorded(), line)), [30, 300000, 1000000, null, 1000]);
    });

    test('statusLineWindow：視窗是 0 或沒有時不沿用', () {
      expect(statusLineWindow(stale('claude-opus-5-5', window: 0), recorded()), isNull);
      expect(statusLineWindow({'at': 1000}, recorded()), isNull);
      expect(statusLineWindow(null, recorded()), isNull);
    });
  });

  group('Antigravity 正規化後的自動壓縮上限', () {
    test('經後端正規化的 statusLine 由 contextDetailFor 與 nativeContextWindow 得到 412K / 512K、自动 512K 與 80%', () {
      const models = AgentModels(
        models: [AgentModel(id: 'Gemini 4 Neon (High)', name: 'Gemini 4 Neon (High)', contextWindow: 1048576)],
        defaults: AgentDefaults(model: 'Gemini 4 Neon (High)', contextWindow: 1048576),
      );
      final normalizedLine = <String, dynamic>{
        'at': 1700000000000,
        'product': 'antigravity',
        'model': {'id': 'Gemini 4 Neon (High)', 'display_name': 'Gemini 4 Neon (High)', 'effort': 'high'},
        'context_window': {
          'total_input_tokens': 411925,
          'used_percentage': 80.4541015625,
          'context_window_size': 512000,
          'raw_context_window_size': 1048576,
        },
      };

      final detail = contextDetailFor(line: normalizedLine, staleLine: normalizedLine, models: models);
      expect(detail, isNotNull);
      expect(detail!.tokens, 411925);
      expect(detail.window, 512000);
      expect(detail.percent, 80);
      expect('${formatContextWindow(detail.tokens)} / ${formatContextWindow(detail.window)}', '412K / 512K');

      final nativeWin = nativeContextWindow(line: normalizedLine, staleLine: normalizedLine, models: models);
      expect(nativeWin, 512000);
      expect('自动 ${formatContextWindow(nativeWin!)}', '自动 512K');

      // 會話自訂上下文上限仍最優先，且「自动」檔位標籤維持原生壓縮上限 512K。
      final overridden = contextDetailFor(
        line: normalizedLine,
        staleLine: normalizedLine,
        sessionContextWindow: 200000,
        models: models,
      );
      expect(overridden!.window, 200000);
      expect(overridden.percent, 100);
      expect(
        nativeContextWindow(
          line: normalizedLine,
          staleLine: normalizedLine,
          sessionContextWindow: 200000,
          models: models,
        ),
        512000,
      );

      // 重連後 AGY_CLI_AUTO_COMPACT_OVERRIDE 生效，statusLine 推算出的視窗已等於自訂上限時，
      // 「自动」檔位回傳 null（顯示「自动」而非「自动 500K」或「自动 1M」）。
      final reconnected500k = <String, dynamic>{
        ...normalizedLine,
        'context_window': {
          'total_input_tokens': 152000,
          'used_percentage': 30.4,
          'context_window_size': 500000,
          'raw_context_window_size': 1048576,
        },
      };
      expect(
        nativeContextWindow(
          line: reconnected500k,
          staleLine: reconnected500k,
          sessionContextWindow: 500000,
          models: models,
        ),
        isNull,
      );
    });
  });
}
