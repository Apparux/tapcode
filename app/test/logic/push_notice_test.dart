// macOS 系統通知的純邏輯（lib/logic/push_notice.dart）：通知串流的解析（server/src/push.rs 的 stream 與 Message::payload）、能不能在
// 通知上直接決定（macos/Sources/TapCode/Backend.swift 的 Waiting.decidable），以及點擊之後打開哪裡。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/app_link.dart';
import 'package:tap_code/logic/page_route.dart';
import 'package:tap_code/logic/push_notice.dart';

Future<List<String>> _decode(List<String> lines) => Stream.fromIterable(lines).transform(const SseDecoder()).toList();

void main() {
  group('SseDecoder', () {
    test('一則一行 data，空行結束；冒號開頭的註解（保持連線）不算', () async {
      expect(await _decode([':', '', 'data: {"title":"甲"}', '', ':keep-alive', '', 'data:{"title":"乙"}', '']), [
        '{"title":"甲"}',
        '{"title":"乙"}',
      ]);
    });

    test('一則好幾行 data 照換行接起來；其他欄位用不到；串流在一則的中途結束時不算', () async {
      expect(await _decode(['event: notice', 'id: 3', 'data: 上', 'data:  下', 'retry: 100', '', 'data: 半']), ['上\n 下']);
    });
  });

  group('PushNotice.parse', () {
    test('等你的那一則：標題、內文、tag、網址、程序坞的數字與種類', () {
      final notice = PushNotice.parse(
        '{"title":"修复登录 · Claude Code","body":"等你批准 · 运行 npm ci","tag":"s1","url":"/#/s/s1","at":1,'
        '"event":"needs_you","badge":2,"session":{"id":"s1","name":"修复登录","cli":"claude"}}',
      )!;
      expect(notice.title, '修复登录 · Claude Code');
      expect(notice.body, '等你批准 · 运行 npm ci');
      expect(notice.tag, 's1');
      expect(notice.badge, 2);
      expect(notice.event, 'needs_you');
      expect(notice.relayed, isFalse);
      expect(notice.route, const SessionRoute('s1'));
      expect(notice.waitingSession, 's1');
    });

    test('這一輪完成的打開交付卡，不問能不能決定；轉來的也不問', () {
      final done = PushNotice.parse('{"title":"甲","body":"完成了 · 修复完成","tag":"s1","url":"/#/s/s1?result"}')!;
      expect(done.route, const SessionRoute('s1', result: true));
      expect(done.waitingSession, isNull);
      final relayed = PushNotice.parse('{"title":"另一台 · 乙","tag":"r:s2","url":"/#/s/s2","relayed":true}')!;
      expect(relayed.route, const SessionRoute('s2'));
      expect(relayed.waitingSession, isNull);
    });

    test('測試通知、額度提醒沒有會話；沒有 tag 時給一個不重複的；沒有標題、不是 JSON 的不顯示', () {
      final test = PushNotice.parse('{"title":"Tap-Code","body":"测试通知：这台设备收得到推送","url":"/"}')!;
      expect(test.route, isNull);
      expect(test.waitingSession, isNull);
      expect(test.badge, isNull);
      expect(test.tag, startsWith('tap-code-'));
      expect(PushNotice.parse('{"body":"没有标题"}'), isNull);
      expect(PushNotice.parse('不是 JSON'), isNull);
      expect(PushNotice.parse('[1]'), isNull);
    });
  });

  test('通知上能直接決定的只有單純的權限請求', () {
    Approval approval(Map<String, Object?> extra) =>
        Approval.fromJson({'id': 'a1', 'tool': 'Bash', 'summary': 'npm ci', ...extra});
    expect(decidableApproval(approval({})), isTrue);
    expect(
      decidableApproval(
        approval({
          'questions': [
            {'question': '用哪一个？', 'options': <Object?>[]},
          ],
        }),
      ),
      isFalse,
    );
    expect(decidableApproval(approval({'drive': true})), isFalse);
    expect(decidableApproval(approval({'tool': 'ExitPlanMode'})), isFalse);
    expect(decidableApproval(approval({'truncated': true})), isFalse);
    // agy 的終端畫面審批要帶頁面的輸入權才能替你按鍵：通知上不提供按鈕。
    expect(decidableApproval(approval({'tool': 'Command', 'screenFingerprint': 'fp-1'})), isFalse);
  });

  group('NoticeTap', () {
    test('點擊等你的通知：打開那台伺服器的那個會話', () {
      final notice = PushNotice.parse('{"title":"甲","tag":"s1","url":"/#/s/s1"}')!;
      final tap = NoticeTap.fromChannel({'action': 'open', 'title': '甲', 'info': noticeInfo(notice, 'backend-a')})!;
      expect(tap.action, NoticeAction.open);
      expect(tap.server, 'backend-a');
      expect(tap.link, const AppLink(session: 's1', servers: ['backend-a']));
      expect(tap.decision, isNull);
    });

    test('點擊這一輪完成的通知：打開後直接看交付卡；沒有會話的只把視窗叫到前面', () {
      final done = PushNotice.parse('{"title":"甲","tag":"s1","url":"/#/s/s1?result"}')!;
      expect(
        NoticeTap.fromChannel({'action': 'open', 'info': noticeInfo(done, 'backend-a')})!.link,
        const AppLink(session: 's1', servers: ['backend-a'], result: true),
      );
      final folder = PushNotice.parse('{"title":"共享","url":"/#/pool/share/f1?server=nas"}')!;
      expect(folder.waitingSession, isNull);
      expect(
        NoticeTap.fromChannel({'action': 'open', 'info': noticeInfo(folder, 'backend-a')})!.link,
        AppLink.pool(const PoolRoute('f1', server: 'nas'), servers: const ['backend-a']),
      );
      final test = PushNotice.parse('{"title":"Tap-Code","url":"/"}')!;
      expect(NoticeTap.fromChannel({'action': 'open', 'info': noticeInfo(test, 'backend-a')})!.link, isNull);
    });

    test('按下「允许」：帶著會話與請求；看不懂的格式是 null', () {
      final notice = PushNotice.parse('{"title":"甲","tag":"s1","url":"/#/s/s1"}')!;
      final info = noticeInfo(notice, 'backend-a', session: 's1', approval: 'a1');
      expect(info, {'server': 'backend-a', 'url': '/#/s/s1', 'session': 's1', 'approval': 'a1'});
      final tap = NoticeTap.fromChannel({'action': 'allow', 'title': '甲', 'info': info})!;
      expect(tap.action, NoticeAction.allow);
      expect(tap.title, '甲');
      expect(tap.decision, (session: 's1', approval: 'a1'));
      expect(NoticeTap.fromChannel({'action': 'dismiss', 'info': info}), isNull);
      expect(NoticeTap.fromChannel('open'), isNull);
    });

    test('沒有生效時的說明', () {
      expect(decisionFailure(true, '该请求已处理'), '允许未生效：该请求已处理');
      expect(decisionFailure(false, '无法连接执行内核'), '拒绝未生效：无法连接执行内核');
    });
  });
}
