// 頁面診斷的純邏輯（lib/logic/page_trace.dart，網頁端 focusTrace.test.ts）：放得進日誌一則的最近一段事件、什麼時候算忽然失去焦點。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/page_trace.dart';

void main() {
  test('事件太多時從最舊的丟起，整則放得進預算，記下丟了幾筆', () {
    final head = <String, Object?>{'kind': 'composer-blur', 'userAgent': 'x' * 200};
    final events = [
      for (var index = 0; index < 200; index++)
        <String, Object?>{'t': index * 10, 'e': 'selection', 'd': 'textarea @$index'},
    ];
    final fit = fitEvents(head, events);
    expect(fit.dropped, greaterThan(0));
    expect(fit.events.last, events.last);
    expect(fit.events.first, events[fit.dropped]);
    final body = {...head, 'dropped': fit.dropped, 'events': fit.events};
    expect(utf8.encode(jsonEncode(body)).length, lessThanOrEqualTo(traceBudget));
  });

  test('放得下就全部送，不寫丟了幾筆', () {
    final fit = fitEvents(
      {'kind': 'composer-blur'},
      [
        {'t': 1, 'e': 'focusin'},
      ],
    );
    expect(fit.dropped, 0);
    expect(fit.events, hasLength(1));
  });

  test('剛碰過頁面是自己點走的；手指還按在輸入卡上（長按）照樣算；頁面在背景不算', () {
    expect(unexpectedBlur(now: 5000, touchedAt: 4500, visible: true), isFalse);
    expect(unexpectedBlur(now: 5000, touchedAt: 3000, visible: true), isTrue);
    expect(unexpectedBlur(now: 5000, touchedAt: 4500, visible: true, holding: true), isTrue);
    expect(unexpectedBlur(now: 5000, touchedAt: 3000, visible: false), isFalse);
  });
}
