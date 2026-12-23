// 送出結果未知時對照排隊清單與團隊時間線的判斷。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/send_confirm.dart';
import 'package:tap_code/logic/team.dart' show TeamEvent;

QueuedMessage _item(String id, String text) => QueuedMessage(id: id, text: text, at: 1);

TeamEvent _event(int seq, String kind, Map<String, dynamic> payload, {String session = 's_lead'}) =>
    TeamEvent(seq: seq, teamId: 't', kind: kind, payload: payload, createdAt: seq, sessionId: session);

void main() {
  test('sendKey 照後端排隊的整理規則比對：去掉控制字元、換行統一、頭尾空白不算', () {
    expect(sendKey('  第一行\r\n第二行\x07 '), '第一行\n第二行');
    expect(sendKey('\x1b[200~贴上的字\x1b[201~'), '贴上的字');
    expect(sendKey('a\tb'), 'a\tb');
  });

  test('newlyQueued：只認送出前不在清單裡的同文字項目', () {
    final queue = [_item('old', '同一句'), _item('other', '别的'), _item('new', ' 同一句\r\n')];
    final before = queuedIdsWithText([_item('old', '同一句'), _item('other', '别的')], '同一句');
    expect(before, {'old'});
    expect(newlyQueued(queue, before, '同一句')?.id, 'new');
    expect(newlyQueued(queue, {'old', 'new'}, '同一句'), isNull);
    expect(newlyQueued([_item('old', '同一句')], before, '同一句'), isNull);
  });

  test('teamMessageLanded：送出之後的同文字訊息才算，排隊提示與交接凍結都算排隊', () {
    final events = [
      _event(5, 'user_msg', {'text': '同一句', 'targetName': '统筹'}),
      _event(7, 'user_msg', {'text': '同一句', 'targetName': '前端'}, session: 's_front'),
      _event(8, 'system', {'text': '成员「前端」正在工作，消息已加入队列，这一轮结束后送出'}, session: 's_front'),
    ];
    // 序號 5 在送出之前：不算。
    final landed = teamMessageLanded(events, 6, '同一句');
    expect(landed, (seq: 7, targetName: '前端', queued: true));
    // 只看到訊息、沒有排隊提示：已送達、未排隊。
    expect(teamMessageLanded(events.take(2).toList(), 4, '同一句'), (seq: 5, targetName: '统筹', queued: false));
    // 別的會話的排隊提示不算這一則的。
    expect(
      teamMessageLanded(
        [
          _event(9, 'user_msg', {'text': '另一句'}),
          _event(10, 'system', {'text': '消息已加入队列'}, session: 's_front'),
        ],
        8,
        '另一句',
      ),
      (seq: 9, targetName: '统筹', queued: false),
    );
    // 交接凍結中的訊息一律排隊。
    expect(
      teamMessageLanded(
        [
          _event(11, 'user_msg', {'text': '交接中', 'handoverTermId': 'term_1'}),
        ],
        10,
        '交接中',
      ),
      (seq: 11, targetName: '统筹', queued: true),
    );
    expect(teamMessageLanded(events, 8, '同一句'), isNull);
    expect(teamMessageLanded(events, 0, '不一样'), isNull);
  });

  test('confirmUnknownSend：讀取失敗照樣重試，找到就停，到期傳回 null', () async {
    var calls = 0;
    final found = await confirmUnknownSend<String>(() async {
      calls++;
      if (calls == 1) throw StateError('仍连不上');
      return calls == 3 ? '找到' : null;
    }, timing: const SendConfirm(window: Duration(seconds: 1), interval: Duration(milliseconds: 10)));
    expect(found, '找到');
    expect(calls, 3);

    calls = 0;
    final missing = await confirmUnknownSend<String>(() async {
      calls++;
      return null;
    }, timing: const SendConfirm(window: Duration(milliseconds: 30), interval: Duration(milliseconds: 10)));
    expect(missing, isNull);
    // 第一次立刻讀，之後每 10 毫秒一次，到期（或滿 4 次）為止；實際的計時器可能稍慢，次數只限上下界。
    expect(calls, inInclusiveRange(2, 4));
  });
}
