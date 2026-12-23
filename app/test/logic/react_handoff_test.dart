// React 網頁端存在 localStorage 的憑據、偏好與草稿怎麼讀（lib/logic/react_handoff.dart，格式照 web/src/storage.ts、diffComments.ts）。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/react_handoff.dart';

final _comment = {
  'id': 'c1',
  'path': 'src/a.ts',
  'line': 3,
  'removed': false,
  'code': 'const a = 1;',
  'note': '改名',
  'at': 1,
};

void main() {
  test('憑據要像 React 存的（64 個十六進位字元），其他的當成沒有', () {
    final token = 'a' * 64;
    expect(reactCredential(token), token);
    expect(reactCredential(null), isNull);
    expect(reactCredential('A' * 64), isNull);
    expect(reactCredential('a' * 63), isNull);
  });

  test('系統通知只認偏好裡的 notify: true', () {
    expect(reactNotify(jsonEncode({'notify': true, 'uiSize': 13})), isTrue);
    expect(reactNotify(jsonEncode({'notify': false})), isFalse);
    expect(reactNotify('{壞掉的'), isFalse);
    expect(reactNotify(null), isFalse);
  });

  test('草稿、逐行評論、審查記號分開讀；空的與讀不懂的略過', () {
    final found = readReactDrafts({
      'tap-code.draft.s1': '写到一半',
      'tap-code.draft.new': '第一句话',
      'tap-code.draft.empty': '',
      'tap-code.draft.comments.s1': jsonEncode([
        _comment,
        {'id': 3},
      ]),
      'tap-code.draft.comments.s2': '[壞掉的',
      'tap-code.draft.reviews': jsonEncode({'r1': 'applied', 'r2': 'sent', 'r3': 'other'}),
      'tap-code.prefs': '{}',
    });
    expect(found.drafts, {'s1': '写到一半', 'new': '第一句话'});
    expect(found.comments.keys, ['s1']);
    expect(found.comments['s1'], [_comment]);
    expect(found.reviews, {'r1': 'applied', 'r2': 'sent'});
    expect(found.reviewsKept, isTrue);
    expect(readReactDrafts({'tap-code.draft.reviews': '壞掉的'}).isEmpty, isTrue);
    expect(reactDraftKey('s1'), 'tap-code.draft.s1');
    expect(reactCommentsKey('s1'), 'tap-code.draft.comments.s1');
  });
}
