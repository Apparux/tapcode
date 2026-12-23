// ⚡ 送進 CLI 的待插入與 CLI 空閒時直接送出的「已发送」暫時氣泡（state/steer_watch.dart）：
// 照網頁端 SessionView.tsx 的 steers、lateSteers 與管它們的兩個 effect。計時器用 testWidgets 的假時間推。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/steer.dart';
import 'package:tap_code/logic/transcript.dart';
import 'package:tap_code/state/steer_watch.dart';

void main() {
  testWidgets('統籌帶圖轉排隊、插入後在工作中落地，不隱藏另一個附件', (tester) async {
    final watch = SteerWatch();
    addTearDown(watch.dispose);
    const a = '.tap-code/uploads/first-a1b2c3.png';
    const b = '.tap-code/uploads/second-123abc.png';
    const preface = '【Tap-Code 角色说明已更新】\n你是统筹。\n\n以下是用户的消息：\n';
    final q = QueuedMessage.fromJson({'id': 'q', 'text': '$preface$a 看图', 'at': 1});
    final other = QueuedMessage.fromJson({'id': 'other', 'text': '$b 看图', 'at': 1});
    final id = watch.addSent('@$a 看图', []);
    final plain = QueuedMessage.fromJson({'id': 'plain', 'text': '看图', 'at': 1});
    expect(watch.visibleQueue([plain, other, q], idleDirect: true).map((e) => e.id), ['plain', 'other']);
    expect(watch.dropQueuedSentFor(id, [other], busy: true, beforeIds: {}), false);
    expect(watch.dropQueuedSentFor(id, [q], busy: true, beforeIds: {}), true);
    watch.state(working: true, running: true);
    watch.beginPromoteToSteer(q.id, q.text, [], leader: true);
    watch.items([UserItem(key: 'record', text: '$preface看图', images: 1, queued: true)]);
    expect(watch.steers, isEmpty);
  });

  testWidgets('統籌前言＋只送圖片經佇列「插入当前回合」後在工作中落地', (tester) async {
    final watch = SteerWatch();
    addTearDown(watch.dispose);
    const a = '.tap-code/uploads/first-a1b2c3.png';
    const preface = '【Tap-Code 角色说明已更新】\n你是统筹。\n\n以下是用户的消息：\n';
    watch.state(working: true, running: true);
    watch.beginPromoteToSteer('q', '$preface$a', [], leader: true);
    watch.items([UserItem(key: 'record', text: preface.trim(), images: 1, queued: true)]);
    expect(watch.steers, isEmpty);
  });

  testWidgets('⚡ 插入純圖送出後往前讀進舊紀錄，不認領舊純圖也不誤標改成新的一輪', (tester) async {
    final watch = SteerWatch();
    addTearDown(watch.dispose);
    const a = '.tap-code/uploads/first-a1b2c3.png';
    final latest = UserItem(key: 'latest', text: '上一则');
    watch.state(working: true, running: true);
    watch.add('@$a', [latest]);
    watch.items([UserItem(key: 'older', text: '', images: 1), latest]);
    expect(watch.steers.map((s) => s.text), ['@$a']);
    expect(watch.late, isEmpty);
  });

  testWidgets('兩則同文但附件張數不同：第二則先到只消掉第二則，且 visibleQueue 同文同附件只藏一則', (tester) async {
    final watch = SteerWatch();
    addTearDown(watch.dispose);
    const a = '.tap-code/uploads/first-a1b2c3.png';
    const b = '.tap-code/uploads/second-123abc.png';
    watch.addSent('@$a 比较', []);
    watch.addSent('@$a @$b 比较', []);
    watch.items([UserItem(key: 'second', text: '比较', images: 2)]);
    expect(watch.steers.map((s) => s.text), ['@$a 比较']);

    final q1 = QueuedMessage.fromJson({'id': 'q1', 'text': '$a 比较', 'at': 1});
    final q2 = QueuedMessage.fromJson({'id': 'q2', 'text': '$a 比较', 'at': 2});
    expect(watch.visibleQueue([q1, q2], idleDirect: true).map((e) => e.id), ['q2']);
  });
  group('SteerWatch', () {
    testWidgets('出現在對話裡就拿掉；接在過程後面的（中途插入）不算改成新的一輪，開始新的一輪的記下來', (tester) async {
      final watch = SteerWatch();
      addTearDown(watch.dispose);
      var notified = 0;
      watch.addListener(() => notified++);
      final before = <Item>[UserItem(key: 'u1', text: '慢慢整理一遍依赖'), StepsItem(key: 's1', steps: const [])];
      watch.add('also check the logs', before);
      watch.add('顺便更新 README', before);
      expect(watch.steers.map((steer) => steer.text), ['also check the logs', '顺便更新 README']);
      expect(notified, 2);
      // 插入當前回合：接在過程後面（不開始新的一輪）。
      watch.items([...before, UserItem(key: 'q1', text: 'also check the logs', queued: true)]);
      expect(watch.steers.map((steer) => steer.text), ['顺便更新 README']);
      expect(watch.late, isEmpty);
      // 改成新的一輪送出：前面是回覆（這一輪做完了）。
      watch.items([
        ...before,
        UserItem(key: 'q1', text: 'also check the logs', queued: true),
        AssistantItem(key: 'a1', text: '做完了'),
        TurnItem(key: 't1', ms: 8000),
        UserItem(key: 'u2', text: '顺便更新 README'),
      ]);
      expect(watch.steers, isEmpty);
      expect(watch.late, {'u2'});
      expect(notified, 4);
    });

    testWidgets('CLI 在工作時留著；這一輪結束 8 秒後還沒出現的拿掉，會話不在跑了馬上拿掉', (tester) async {
      final watch = SteerWatch();
      addTearDown(watch.dispose);
      watch.add('also check the logs', const []);
      watch.state(working: true, running: true);
      await tester.pump(const Duration(seconds: 30));
      expect(watch.steers, hasLength(1));
      // 這一輪結束：8 秒後拿掉；中間又開始工作就不拿。
      watch.state(working: false, running: true);
      await tester.pump(const Duration(seconds: 7));
      watch.state(working: true, running: true);
      await tester.pump(const Duration(seconds: 5));
      expect(watch.steers, hasLength(1));
      watch.state(working: false, running: true);
      await tester.pump(const Duration(milliseconds: 7900));
      expect(watch.steers, hasLength(1));
      await tester.pump(const Duration(milliseconds: 200));
      expect(watch.steers, isEmpty);
      // 會話結束了：馬上拿掉。
      watch.add('再一则', const []);
      watch.state(working: true, running: false);
      await tester.pump(Duration.zero);
      expect(watch.steers, isEmpty);
    });

    testWidgets('CLI 空閒直接送出：立即顯示「已发送」、不混進 inserts、落地不標遲到、同文字逐一消去且失敗可撤回', (tester) async {
      final watch = SteerWatch();
      addTearDown(watch.dispose);
      final before = <Item>[UserItem(key: 'u1', text: '旧消息')];

      final sentId = watch.addSent('你好', before);
      final dupId = watch.addSent('你好', before);
      watch.add('现在插入', before);

      expect(watch.steers.map((e) => (e.text, e.kind)), [
        ('你好', PendingSendKind.sent),
        ('你好', PendingSendKind.sent),
        ('现在插入', PendingSendKind.steer),
      ]);
      // 終端狀態列小膠囊與清單的「待插入」只包含 ⚡ 插入，不包含一般直接送出。
      expect(watch.inserts.map((e) => e.text), ['现在插入']);

      // 紀錄出現一則「你好」：只消掉第一筆，且不進 late。
      final afterFirst = [...before, UserItem(key: 'u2', text: '你好')];
      watch.items(afterFirst);
      expect(watch.steers.where((e) => e.text == '你好'), hasLength(1));
      expect(watch.late, isEmpty);

      // 後續紀錄只多了回覆，不可誤消第二則同文字。
      watch.items([...afterFirst, AssistantItem(key: 'a1', text: '收到')]);
      expect(watch.steers.where((e) => e.text == '你好'), hasLength(1));

      // 送出失敗撤回剩餘的 dupId。
      watch.remove(dupId);
      expect(watch.steers.where((e) => e.text == '你好'), isEmpty);
      expect(sentId, isNot(dupId));
    });

    testWidgets('清單轉「插入当前回合」帶 fromQueueId（統籌自動剝前言）、不重複建兩則且失敗可回滾', (tester) async {
      const preface = '【Tap-Code 角色说明已更新】\n成员说明已更新。\n\n以下是用户的消息：\n';
      final watch = SteerWatch();
      addTearDown(watch.dispose);
      final before = <Item>[UserItem(key: 'u0', text: '旧消息')];

      final snap = watch.beginPromoteToSteer('q1', '$preface马上排查', before, leader: true);
      expect(snap.created, isTrue);
      expect(watch.steers, hasLength(1));
      expect(watch.steers.single.kind, PendingSendKind.steer);
      expect(watch.steers.single.fromQueueId, 'q1');
      expect(watch.steers.single.text, '马上排查');
      expect(watch.inserts, hasLength(1));

      // 同 queueId 重複呼叫不補建第二則。
      final dup = watch.beginPromoteToSteer('q1', '$preface马上排查', before, leader: true);
      expect(dup.created, isFalse);
      expect(watch.steers, hasLength(1));

      // 失敗回滾：撤回剛建立的待插入氣泡。
      watch.rollbackPromoteToSteer(snap);
      expect(watch.steers, isEmpty);

      // 一般會話不剝使用者自打的【Tap-Code …】前言格式。
      final plainSnap = watch.beginPromoteToSteer('q2', '$preface保留原文', before, leader: false);
      expect(watch.steers.single.text, '$preface保留原文');
      watch.rollbackPromoteToSteer(plainSnap);
      expect(watch.steers, isEmpty);
    });

    testWidgets('統籌對話頁：帶團隊前言與自打【Tap-Code …】皆準確落地消除；送出瞬間轉忙改排隊時撤回「已发送」', (tester) async {
      const preface = '【Tap-Code 角色说明已更新】\n你是统筹，负责协调任务。\n\n以下是用户的消息：\n';

      // 1. 統籌空閒送出原文，紀錄中帶團隊前言，比對成功並立即消除。
      final w1 = SteerWatch();
      addTearDown(w1.dispose);
      w1.addSent('後台命令是什麼還在跑，很久了', const []);
      expect(w1.steers, hasLength(1));
      w1.items([UserItem(key: 'u-leader-1', text: '$preface後台命令是什麼還在跑，很久了')]);
      expect(w1.steers, isEmpty);

      // 2. 使用者自打【Tap-Code …】開頭（含分隔行），原文原樣保留且紀錄回來後準確消除。
      final w2 = SteerWatch();
      addTearDown(w2.dispose);
      const userRaw = '【Tap-Code 团队说明】\n以下是用户的消息：\n用户自己贴的原文';
      w2.addSent(userRaw, const []);
      expect(w2.steers.single.text, userRaw);
      w2.items([UserItem(key: 'u-raw', text: userRaw)], typed: (body) => body == userRaw);
      expect(w2.steers, isEmpty);

      // 3. 送出瞬間 CLI 剛好轉忙，後端把訊息留在 pending／queued 佇列等待：僅撤回該筆 pendingId，不誤刪既有同文字「已发送」。
      final w3 = SteerWatch();
      addTearDown(w3.dispose);
      final firstId = w3.addSent('继续', const []);
      final secondId = w3.addSent('继续', const []);
      expect(w3.steers, hasLength(2));
      expect(
        w3.dropQueuedSentFor(
          secondId,
          [
            QueuedMessage.fromJson({'id': 'q-old', 'text': '继续', 'at': 1, 'state': 'pending'}),
          ],
          busy: true,
          beforeIds: const {'q-old'},
        ),
        isFalse,
      );
      expect(w3.steers, hasLength(2));
      expect(
        w3.dropQueuedSentFor(
          secondId,
          [
            QueuedMessage.fromJson({'id': 'q-busy', 'text': '$preface继续', 'at': 2, 'state': 'queued'}),
          ],
          busy: true,
          beforeIds: const {'q-old'},
        ),
        isTrue,
      );
      expect(w3.steers.map((e) => e.id), [firstId]);

      // 4. 若 CLI 仍空閒（busy == false），不提前撤回「已发送」，等紀錄落地才消去。
      final w4 = SteerWatch();
      addTearDown(w4.dispose);
      final idleId = w4.addSent('空闲直发的这句', const []);
      expect(
        w4.dropQueuedSentFor(
          idleId,
          [
            QueuedMessage.fromJson({'id': 'q-idle', 'text': '空闲直发的这句', 'at': 1, 'state': 'pending'}),
          ],
          busy: false,
          beforeIds: const {},
        ),
        isFalse,
      );
      expect(w4.steers, hasLength(1));
      w4.items([UserItem(key: 'u-idle', text: '空闲直发的这句')]);
      expect(w4.steers, isEmpty);

      // 5. visibleQueue：excludePromoted 排除已轉 ⚡ 插入的 fromQueueId；idleDirectBeforeIds 保留送出前既有的同文字項目。
      final w5 = SteerWatch();
      addTearDown(w5.dispose);
      w5.addSent('同句', const []);
      w5.beginPromoteToSteer('q-promo', '马上插入', const []);
      final visible = w5.visibleQueue(
        [
          QueuedMessage.fromJson({'id': 'q-old', 'text': '同句', 'at': 1, 'state': 'pending'}),
          QueuedMessage.fromJson({'id': 'q-new', 'text': '$preface同句', 'at': 2, 'state': 'pending'}),
          QueuedMessage.fromJson({'id': 'q-promo', 'text': '马上插入', 'at': 3, 'state': 'sending'}),
          QueuedMessage.fromJson({'id': 'q-fail', 'text': '同句', 'at': 4, 'state': 'failed'}),
        ],
        idleDirect: true,
        excludePromoted: true,
        idleDirectBeforeIds: const {'q-old'},
      );
      expect(visible.map((item) => item.id), ['q-old', 'q-fail']);
    });
  });
}
