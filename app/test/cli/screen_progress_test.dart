import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/agy_screen.dart';
import 'package:tap_code/cli/claude_screen.dart';
import 'package:tap_code/cli/codex_screen.dart';
import 'package:tap_code/logic/transcript.dart';

void main() {
  group('三外掛上下文壓縮與限額終端偵測', () {
    test('Claude Code 辨識壓縮進度列與限額提示', () {
      expect(claudeCompacting(['  ✢ Compacting conversation… (3s)']), isTrue);
      expect(claudeCompacting(['  Auto-compacting…']), isTrue);
      expect(claudeCompacting(['普通對話回覆提到 Compacting conversation']), isFalse);
      expect(
        claudeLimitNotice(["  ⎿  You've hit your 5-hour limit · resets 2:30pm (UTC)"]),
        "You've hit your 5-hour limit · resets 2:30pm (UTC)",
      );
      expect(
        claudeLimitNotice(['● Usage limit reached · continuing automatically at 2:30pm']),
        'Usage limit reached · continuing automatically at 2:30pm',
      );
    });

    test('Antigravity 辨識壓縮進度列與真實限額錯誤列（含折行、過期過濾與排除誤報）', () {
      expect(agyCompacting(['  ⣷ Compacting conversation...']), isTrue);
      expect(agyCompacting(['  Compacting conversation...']), isTrue);
      expect(agyCompacting(['  Working...']), isFalse);
      expect(agyLimitNotice(['  Quota available']), isNull);
      expect(agyLimitNotice(['  alex@example.com (Antigravity Starter Quota)']), isNull);
      expect(agyLimitNotice(['  ⚠ Consumes usage limits faster']), isNull);
      expect(
        agyLimitNotice(['  Error 429, Message: Quota exhausted, Status: RESOURCE_EXHAUSTED']),
        contains('RESOURCE_EXHAUSTED'),
      );
      expect(agyLimitNotice(['  Quota exhausted, try again later']), contains('Quota exhausted'));
      // 實戰終端原文：Individual quota reached / Third-party quota reached。
      expect(
        agyLimitNotice([
          '⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 44m25s.',
          'Error ID: fb6a9346-f8d1-46b6-8ace-c58c60ee5fa2-2793',
          '────────────────────────────────────────────────────',
          '> ',
          '────────────────────────────────────────────────────',
          '? for shortcuts                                      auto · Gemini',
        ]),
        'Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 44m25s.',
      );
      expect(
        agyLimitNotice([
          '⚠ Third-party quota reached. Please switch to Gemini models or upgrade your subscription to increase your limits. Resets in 4h44m46s.',
          'Error ID: abc-123',
        ]),
        contains('Third-party quota reached'),
      );
      // 窄終端未合併折行時也能把下一行的 Resets in 拼齊。
      expect(
        agyLimitNotice([
          '⚠ Individual quota reached. Please upgrade your subscription to increase your',
          'limits. Resets in 1h11m32s.',
          'Error ID: xyz-456',
          '> ',
        ]),
        'Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 1h11m32s.',
      );
      // 限額後使用者發起新一輪對話且開始工作時，不應再殘留舊限額提示。
      expect(
        agyLimitNotice([
          '⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 44m25s.',
          'Error ID: fb6a9346-2793',
          '────────────────────────────────────────────────────',
          '> 1. 继续任务',
          '○ Thought for 12s',
          '● Ran git status',
          '> ',
        ]),
        isNull,
      );
    });

    test('Codex 辨識壓縮進度列（含窄螢幕折行）與真實限額提示，排除快速模式說明', () {
      expect(codexCompacting(['• Compacting context (4s · esc to interrupt)']), isTrue);
      expect(codexCompacting(['• Compacting context', '  (4s · esc to interrupt)']), isTrue);
      expect(codexCompacting(['• Done compacting']), isFalse);
      expect(codexLimitNotice(['Usage limit reached. Try again later.']), 'Usage limit reached. Try again later.');
      expect(
        codexLimitNotice(['⚠ Usage limit reached · limit resets 2:30pm']),
        'Usage limit reached · limit resets 2:30pm',
      );
      expect(codexLimitNotice(['⚠ Consumes usage limits faster']), isNull);
    });

    test('workFolds 不會將錯誤與限額提示摺疊進工作過程', () {
      final items = <Item>[
        UserItem(key: 'u1', at: 1000, text: '繼續'),
        StepsItem(
          key: 's1',
          at: 1100,
          steps: [ToolStep(key: 't1', id: 't1', name: 'Read', summary: 'a.dart')],
        ),
        ErrorItem(key: 'e1', at: 1500, text: "You've hit your 5-hour limit · resets 4pm (UTC)"),
        AssistantItem(key: 'a1', at: 2000, text: '已恢復並完成。'),
      ];
      final folds = workFolds(items);
      expect(folds.length, 1);
      expect(folds.single.start, 1);
      expect(folds.single.end, 2);
    });
  });
}
