// 送出後留在 CLI 輸入框裡的追蹤（state/unsent_watch.dart）：照網頁端 SessionView.tsx 的 unsent、unsentShown 與管它們的
// 兩個 effect（送出 4 秒後看一次，提示出現之後每 2 秒再看）。計時器用 testWidgets 的假時間推。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/state/unsent_watch.dart';

// Claude Code 的輸入框（上下各一條分隔線）。
List<String> _claude(String input) => ['⏺ 已完成。', '', '─' * 40, '❯ $input', '─' * 40, '  ⏸ manual mode on'];

void main() {
  group('UnsentWatch', () {
    testWidgets('送出 4 秒後 CLI 空著、輸入框裡還是這則才提示；之後每 2 秒再看，送出了就收起', (tester) async {
      var screen = _claude('卡在输入框 再看看');
      final watch = UnsentWatch(read: () => screen);
      addTearDown(watch.dispose);
      watch.watch('卡在输入框 再看看', const [], agent: 'claude');
      watch.state(working: false, waiting: false, running: true);
      await tester.pump(const Duration(milliseconds: 3900));
      expect(watch.shown, isFalse);
      await tester.pump(const Duration(milliseconds: 200));
      expect(watch.shown, isTrue);
      // 提示出現之後（會話畫面重畫時給一次狀態）每 2 秒看一次。
      watch.state(working: false, waiting: false, running: true);
      await tester.pump(const Duration(seconds: 2));
      expect(watch.shown, isTrue);
      screen = _claude('');
      await tester.pump(const Duration(seconds: 2));
      expect(watch.shown, isFalse);
      expect(watch.pending, isNull);
    });

    testWidgets('輸入框裡不是這則（已經送出、畫面上是選單）就不提醒；CLI 開始工作、在等你選擇或出現在對話裡就不再追', (tester) async {
      final watch = UnsentWatch(read: () => _claude(''));
      addTearDown(watch.dispose);
      watch.watch('修复登录页', const [], agent: 'claude');
      watch.state(working: false, waiting: false, running: true);
      await tester.pump(const Duration(seconds: 4));
      expect(watch.pending, isNull);

      final stuck = UnsentWatch(read: () => _claude('修复登录页'));
      addTearDown(stuck.dispose);
      for (final (working, waiting, running) in [(true, false, true), (false, true, true), (false, false, false)]) {
        stuck.watch('修复登录页', const [], agent: 'claude');
        stuck.state(working: working, waiting: waiting, running: running);
        await tester.pump(Duration.zero);
        expect(stuck.pending, isNull, reason: 'working=$working waiting=$waiting running=$running');
      }
      // 出現在對話裡：不再追。
      stuck.watch('修复登录页', [UserItem(key: 'u1', text: '修复登录页')], agent: 'claude');
      stuck.items([UserItem(key: 'u1', text: '修复登录页'), UserItem(key: 'u2', text: '修复登录页')]);
      expect(stuck.pending, isNull);
    });

    testWidgets('按回车送出：先收起，4 秒後再看一次；訊息裡的物件替代字元不算', (tester) async {
      var screen = _claude('看这张图');
      final watch = UnsentWatch(read: () => screen);
      addTearDown(watch.dispose);
      watch.watch('看\uFFFC这张图', const [], agent: 'claude');
      expect(watch.pending?.text, '看这张图');
      watch.state(working: false, waiting: false, running: true);
      await tester.pump(const Duration(seconds: 4));
      expect(watch.shown, isTrue);
      watch.hide();
      watch.state(working: false, waiting: false, running: true);
      expect(watch.shown, isFalse);
      await tester.pump(const Duration(seconds: 2));
      expect(watch.shown, isFalse);
      await tester.pump(const Duration(seconds: 2));
      expect(watch.shown, isTrue);
      // 關掉提示：不再追。
      watch.clear();
      screen = _claude('看这张图');
      await tester.pump(const Duration(seconds: 6));
      expect(watch.shown, isFalse);
    });
  });
}
