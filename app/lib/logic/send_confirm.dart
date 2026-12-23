// 送出結果未知（逾時、連線中斷：`ApiError` 的 status 0）時，對照後端的排隊清單或團隊時間線確認訊息是否已收下。
// 後端可能在用戶端放棄等候之後才排進佇列；這時把原文放回輸入框，使用者會看到排隊清單有這則、輸入框也還是這則。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../api/models.dart';
import 'team.dart' show TeamEvent;

/// 會話排隊結果未知、對照期滿仍查不到時的提示：不確定請求有沒有到後端，不寫成「无法连接执行内核」。
const queueUnconfirmedNotice = '未能确认消息是否已加入队列，请查看队列与对话后再发送';

/// 確認的時間與間隔：最多對照這麼久，第一次立刻讀，之後每隔 [interval] 讀一次。
class SendConfirm {
  const SendConfirm({this.window = const Duration(seconds: 15), this.interval = const Duration(seconds: 1)});

  final Duration window;
  final Duration interval;
}

/// 結果未知時對照的時間：會話排隊與團隊發送共用（測試可縮短）。
@visibleForTesting
SendConfirm unknownSendConfirm = const SendConfirm();

/// 反覆執行 [check]，傳回第一個非 null 的結果；到期仍沒有時傳回 null。單次讀取失敗（仍連不上）不中斷，下一次再讀。
/// 期限照 `clock`（測試的假時間也跑得一樣）；連不上時單次讀取本身就要等到逾時，所以另外以次數為上限。
Future<T?> confirmUnknownSend<T>(Future<T?> Function() check, {SendConfirm? timing}) async {
  final window = timing ?? unknownSendConfirm;
  final deadline = clock.now().add(window.window);
  final rounds = window.interval.inMicroseconds <= 0
      ? 1
      : window.window.inMicroseconds ~/ window.interval.inMicroseconds + 1;
  for (var round = 0; round < rounds; round++) {
    if (round > 0) {
      if (clock.now().add(window.interval).isAfter(deadline)) break;
      await Future<void>.delayed(window.interval);
    }
    try {
      final found = await check();
      if (found != null) return found;
    } catch (_) {
      // 仍連不上或讀取失敗：照樣等下一次，到期才算沒送出。
    }
  }
  return null;
}

/// 後端存進排隊清單前會去掉控制字元、`\r\n` 換成 `\n`（server/src/queue.rs 的 `clean`）；比對前兩邊照同樣的規則整理。
String sendKey(String text) => text
    .replaceAll('\x1b[200~', '')
    .replaceAll('\x1b[201~', '')
    .replaceAll('\r\n', '\n')
    .split('')
    .where((char) {
      final code = char.codeUnitAt(0);
      final control = code < 0x20 || (code >= 0x7f && code < 0xa0);
      return !control || char == '\n' || char == '\t';
    })
    .join()
    .trim();

/// 送出前排隊清單裡跟這則文字相同的項目 ID：之後出現不在其中的同文字項目，就是這次排進去的。
Set<String> queuedIdsWithText(List<QueuedMessage> queue, String text) {
  final key = sendKey(text);
  return {
    for (final item in queue)
      if (sendKey(item.text) == key) item.id,
  };
}

/// 排隊清單裡有這次排進去的項目（同文字、ID 不在送出前的 [before] 裡）時傳回它。
QueuedMessage? newlyQueued(List<QueuedMessage> queue, Set<String> before, String text) {
  final key = sendKey(text);
  for (final item in queue) {
    if (!before.contains(item.id) && sendKey(item.text) == key) return item;
  }
  return null;
}

/// 團隊時間線裡有這次送出的使用者訊息（序號在 [afterSeq] 之後、文字相同的 `user_msg`）時，傳回它的序號、收件人名稱與是否排進佇列。
/// 後端排進佇列時在 `user_msg` 之後緊接寫一則同會話、含「已加入队列」的系統訊息；交接凍結中的訊息一律排隊（帶 `handoverTermId`）。
({int seq, String targetName, bool queued})? teamMessageLanded(List<TeamEvent> events, int afterSeq, String text) {
  final key = sendKey(text);
  for (var index = 0; index < events.length; index++) {
    final event = events[index];
    if (event.seq <= afterSeq || event.kind != 'user_msg' || sendKey(event.text) != key) continue;
    final name = event.payload['targetName'];
    var queued = event.payload['handoverTermId'] != null;
    for (final later in events.skip(index + 1)) {
      if (later.kind == 'system' && later.sessionId == event.sessionId && later.text.contains('已加入队列')) {
        queued = true;
        break;
      }
      if (later.kind == 'user_msg') break;
    }
    return (seq: event.seq, targetName: name is String && name.isNotEmpty ? name : '统筹', queued: queued);
  }
  return null;
}
